#!/usr/bin/env node
// Cross-platform zero-dependency Node.js fallback helper for qa-fork on macOS & Linux.

import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";
import { execFileSync } from "node:child_process";

function parseQaArgs(rawInput) {
  let clean = String(rawInput || "").trim();
  const reqMatch = clean.match(/<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/);
  if (reqMatch) clean = reqMatch[1].trim();

  const m = clean.match(/^\/qa(?:\s+([\s\S]*))?$/i);
  if (!m) return null;

  const rest = (m[1] || "").trim();
  const parsed = {
    newWindow: false,
    noRemoteControl: false,
    keep: false,
    installHotkey: false,
    uninstallHotkey: false,
    hotkey: "",
    model: "",
    question: "",
  };

  if (rest) {
    const tokens = [];
    const re = /"([^"]*)"|'([^']*)'|(\S+)/g;
    let tm;
    while ((tm = re.exec(rest)) !== null) {
      tokens.push(tm[1] ?? tm[2] ?? tm[3]);
    }
    const qParts = [];
    for (let i = 0; i < tokens.length; i++) {
      const t = tokens[i];
      if (t === "--new-window") parsed.newWindow = true;
      else if (t === "--no-remote-control") parsed.noRemoteControl = true;
      else if (t === "--keep") parsed.keep = true;
      else if (t === "--install-hotkey") parsed.installHotkey = true;
      else if (t === "--uninstall-hotkey") parsed.uninstallHotkey = true;
      else if (t === "--key" && i + 1 < tokens.length) parsed.hotkey = tokens[++i];
      else if (t === "--model" && i + 1 < tokens.length) parsed.model = tokens[++i];
      else qParts.push(t);
    }
    parsed.question = qParts.join(" ").trim();
  }
  return parsed;
}

function formatAskQuestion(tc) {
  const args = tc && typeof tc.args === "object" ? tc.args : null;
  if (!args || args.questions === undefined || args.questions === null) return "";
  let qList = args.questions;
  for (let i = 0; i < 2; i++) {
    if (typeof qList === "string") {
      try {
        qList = JSON.parse(qList);
      } catch {
        break;
      }
    }
  }
  if (typeof qList === "string") return qList.trim();
  if (!Array.isArray(qList)) return "";
  const lines = [];
  qList.forEach((q, idx) => {
    if (!q || typeof q !== "object") return;
    const qText = String(q.question || "").trim();
    if (!qText) return;
    const suffix = q.is_multi_select ? " *(multi-select)*" : "";
    lines.push(`**Q${idx + 1}**: ${qText}${suffix}`);
    if (Array.isArray(q.options)) {
      for (const o of q.options) lines.push(`- ${o}`);
    }
  });
  return lines.join("\n").trim();
}

function buildHandoff(transcriptFile, origConvId, workDir, artifactDir, userQuestion) {
  const maxChars = 55000;
  const turns = [];
  const touchedFiles = new Set();

  if (transcriptFile && fs.existsSync(transcriptFile)) {
    const lines = fs.readFileSync(transcriptFile, "utf8").split(/\r?\n/);
    for (const line of lines) {
      if (!line.trim()) continue;
      let entry;
      try {
        entry = JSON.parse(line);
      } catch {
        continue;
      }
      const etype = String(entry.type || "");
      const stepIdx = entry.step_index ?? "";
      let rawContent = entry.content ?? "";
      if (typeof rawContent !== "string") rawContent = JSON.stringify(rawContent);

      if (etype === "USER_INPUT") {
        let text = rawContent;
        const m = text.match(/<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/);
        if (m) text = m[1].trim();
        else text = text.replace(/<ADDITIONAL_METADATA>[\s\S]*?<\/ADDITIONAL_METADATA>/g, "").trim();
        if (/^\/qa(\s|$)/i.test(text)) continue;
        if (text) turns.push(`### User (Step ${stepIdx})\n${text}`);
      } else if (etype === "PLANNER_RESPONSE") {
        const text = rawContent.trim();
        if (text) turns.push(`### Assistant (Step ${stepIdx})\n${text}`);
        if (Array.isArray(entry.tool_calls)) {
          for (const tc of entry.tool_calls) {
            if (!tc || typeof tc !== "object") continue;
            const tcName = String(tc.name || "");
            if (tcName === "ask_question") {
              const qf = formatAskQuestion(tc);
              if (qf) turns.push(`### Assistant Question (Step ${stepIdx}, ask_question)\n${qf}`);
            } else if ((tcName === "write_file" || tcName === "edit_file") && tc.args && tc.args.Path) {
              let rawP = tc.args.Path;
              if (typeof rawP === "string") {
                try {
                  const dec = JSON.parse(rawP);
                  if (typeof dec === "string") rawP = dec;
                } catch {}
                touchedFiles.add(rawP);
              }
            }
          }
        }
      } else if (etype === "GENERIC") {
        if (/(?:write_file|edit_file)/.test(rawContent)) {
          const pm = rawContent.match(/"Path"\s*:\s*"([^"]+)"/);
          if (pm) touchedFiles.add(pm[1].replace(/\\\\/g, "\\"));
        }
      }
    }
  }

  const selected = [];
  if (turns.length > 0) {
    let budget = maxChars;
    let first = turns[0];
    if (turns.length === 1) {
      if (first.length > budget) first = first.slice(0, budget) + "\n...[truncated]";
      selected.push(first);
    } else {
      const firstCap = Math.min(first.length, 8000);
      const firstChunk = first.length > firstCap ? first.slice(0, firstCap) + "\n...[truncated]" : first;
      budget -= firstChunk.length;

      const tail = [];
      let omitted = 0;
      for (let i = turns.length - 1; i >= 1; i--) {
        const item = turns[i];
        if (item.length <= budget) {
          tail.unshift(item);
          budget -= item.length + 4;
        } else {
          omitted = i;
          break;
        }
      }
      selected.push(firstChunk);
      if (omitted > 0) {
        selected.push(
          `*(... ${omitted} earlier turns omitted for brevity; full history available in \`transcript.jsonl\` below ...)*`
        );
      }
      selected.push(...tail);
    }
  }

  const transcriptFull = transcriptFile ? path.join(path.dirname(transcriptFile), "transcript_full.jsonl") : "";
  const filesSection =
    touchedFiles.size > 0
      ? `\n## Files Touched in Main Conversation\n${[...touchedFiles]
          .sort()
          .map((p) => `- \`${p}\``)
          .join("\n")}\n`
      : "";
  const historyBody =
    selected.length > 0
      ? selected.join("\n\n")
      : "*(No prior messages found in transcript; inspect `transcript.jsonl` directly if needed.)*";
  const opening = userQuestion
    ? `## Note on User's Focus\nThe user invoked \`/qa\` with this initial question in mind:\n${userQuestion}`
    : "## Ready for Follow-Up Q&A\nThe user is now asking follow-up questions about the main conversation above. Answer directly and concisely based on this context (and read workspace files or `transcript.jsonl` only if extra detail is needed).";

  const brainRoot = artifactDir ? path.dirname(artifactDir) : "";

  return (
    "# Independent Q&A Fork of Main Conversation (Injected Session Context)\n\n" +
    "## Role & Rules\n" +
    "You are an independent, lightweight **read-only Q&A companion** forked from an active main Antigravity conversation so the user can ask unlimited follow-up questions without affecting the main session.\n" +
    '- You ALREADY have the main conversation\'s history below - never ask the user "what conversation/file are you referring to?" when the answer is in the history or source files below.\n' +
    `- **Live Updates & New Subagents**: The history below is a snapshot taken when this Q&A session opened. Whenever the user asks about newer turns, latest progress, or newly spawned subagents not shown below, immediately read the tail of \`Compact Transcript\` (\`transcript.jsonl\`) to check the live main conversation; if it shows a subagent \`conversationId\` (e.g. from \`invoke_subagent\`), also read \`${brainRoot}/<subagent-id>/.system_generated/logs/transcript.jsonl\` to inspect that subagent's live progress.\n` +
    "- Stay **read-only** by default: you may read workspace files, artifacts, and the source transcripts below if needed, but do **not** edit files or run mutating commands unless the user explicitly asks.\n" +
    "- Answer concisely in the same language the user used in the conversation below.\n\n" +
    "## Source Conversation Reference\n" +
    `- **Original Conversation ID**: \`${origConvId}\`\n` +
    `- **Workspace Directory**: \`${workDir}\`\n` +
    `- **Artifacts Directory**: \`${artifactDir}\`\n` +
    `- **Compact Transcript**: \`${transcriptFile}\`\n` +
    `- **Full Transcript**: \`${transcriptFull}\`\n` +
    `${filesSection}\n` +
    "## Original Conversation History\n" +
    `${historyBody}\n\n` +
    "---\n" +
    `${opening}\n`
  );
}

function getAgyMetaMap(agyBin) {
  const map = new Map();
  if (!agyBin) return map;
  try {
    const out = execFileSync(agyBin, ["conversations", "list", "--limit", "0"], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
      timeout: 5000,
    });
    for (const line of out.split(/\r?\n/)) {
      const m = line.match(
        /^\s*([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\s+\S+\s+\S+\s+\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}\s+(\S+)\s+(.*)$/i
      );
      if (m) map.set(m[1], { status: m[2].trim().toLowerCase(), title: m[3].trim() });
    }
  } catch {}
  return map;
}

function getPreviewSnippet(tPath) {
  let firstUser = "";
  let lastSnippet = "";
  try {
    const lines = fs.readFileSync(tPath, "utf8").split(/\r?\n/);
    for (const line of lines.slice(0, 10)) {
      if (line.includes('"type":"USER_INPUT"')) {
        try {
          let c = String(JSON.parse(line).content || "");
          const m = c.match(/<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/);
          if (m) c = m[1].trim();
          c = c.replace(/\s+/g, " ").trim();
          firstUser = c.length > 70 ? c.slice(0, 70) + "..." : c;
          break;
        } catch {}
      }
    }
    for (let i = lines.length - 1; i >= 0; i--) {
      const line = lines[i];
      if (line.includes('"type":"PLANNER_RESPONSE"')) {
        try {
          const o = JSON.parse(line);
          const c = String(o.content || "").trim();
          if (c) {
            const s = c.replace(/\s+/g, " ").trim();
            lastSnippet = s.length > 75 ? s.slice(0, 75) + "..." : s;
            break;
          }
          if (Array.isArray(o.tool_calls)) {
            for (const tc of o.tool_calls) {
              if (tc && tc.name === "ask_question") {
                const qf = formatAskQuestion(tc).replace(/\s+/g, " ").trim();
                if (qf) {
                  lastSnippet = "[Choice] " + (qf.length > 75 ? qf.slice(0, 75) + "..." : qf);
                  break;
                }
              }
            }
            if (lastSnippet) break;
          }
        } catch {}
      } else if (line.includes('"type":"USER_INPUT"')) {
        try {
          let c = String(JSON.parse(line).content || "");
          const m = c.match(/<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/);
          if (m) c = m[1].trim();
          c = c.replace(/\s+/g, " ").trim();
          if (c && !/^\/qa(\s|$)/i.test(c)) {
            lastSnippet = "User: " + (c.length > 75 ? c.slice(0, 75) + "..." : c);
            break;
          }
        } catch {}
      }
    }
  } catch {}
  return { firstUser, lastSnippet: lastSnippet || firstUser };
}

function formatRelAge(mtimeMs) {
  const sec = Math.max(1, Math.floor((Date.now() - mtimeMs) / 1000));
  if (sec < 60) return `${sec}s ago`;
  if (sec < 3600) return `${Math.floor(sec / 60)}m ago`;
  if (sec < 86400) return `${Math.floor(sec / 3600)}h ago`;
  return `${Math.floor(sec / 86400)}d ago`;
}

function uriToLocalPath(uri) {
  if (!uri) return "";
  const raw = String(uri).trim();
  if (!raw.startsWith("file://")) return raw;
  try {
    const u = new URL(raw);
    let p = decodeURIComponent(u.pathname || "");
    if (p.length >= 3 && p[0] === "/" && p[2] === ":") p = p.slice(1);
    return p;
  } catch {
    return raw.replace(/^file:\/\/\/?/, "");
  }
}

function normalizeWsPath(p) {
  if (!p) return "";
  let s = String(p).trim().replace(/\\/g, "/");
  while (s.length > 1 && s.endsWith("/") && !(s.length === 3 && s[1] === ":")) {
    s = s.slice(0, -1);
  }
  if (process.platform === "win32" || (s.length >= 2 && s[1] === ":")) {
    s = s.toLowerCase();
  }
  return s;
}

function getWorkspaceMap(appDataDir, convIds) {
  const res = new Map();
  if (!appDataDir || !convIds || convIds.length === 0) return res;
  const dbPath = path.join(appDataDir, "conversation_summaries.db");
  if (!fs.existsSync(dbPath)) return res;

  const validIds = convIds.filter((id) => /^[0-9a-fA-F-]+$/.test(id));
  if (validIds.length === 0) return res;

  try {
    const sqlite = createRequire(import.meta.url)("node:sqlite");
    const db = new sqlite.DatabaseSync(dbPath, { readOnly: true });
    const ph = validIds.map(() => "?").join(",");
    const rows = db
      .prepare(`SELECT conversation_id, workspace_uris FROM conversation_summaries WHERE conversation_id IN (${ph})`)
      .all(...validIds);
    db.close();
    for (const r of rows) {
      try {
        const arr = JSON.parse(r.workspace_uris || "[]");
        if (Array.isArray(arr)) {
          const paths = arr.map(uriToLocalPath).filter(Boolean);
          if (paths.length > 0) res.set(r.conversation_id, paths);
        }
      } catch {}
    }
    return res;
  } catch {}

  try {
    const inList = validIds.map((id) => `'${id}'`).join(",");
    const sql = `SELECT conversation_id, workspace_uris FROM conversation_summaries WHERE conversation_id IN (${inList});`;
    const out = execFileSync("sqlite3", ["-readonly", "-separator", "\t", dbPath, sql], {
      encoding: "utf8",
      timeout: 3000,
      stdio: ["ignore", "pipe", "ignore"],
    });
    for (const line of out.split(/\r?\n/)) {
      const idx = line.indexOf("\t");
      if (idx < 0) continue;
      const cid = line.slice(0, idx).trim();
      const rawUris = line.slice(idx + 1).trim();
      try {
        const arr = JSON.parse(rawUris || "[]");
        if (Array.isArray(arr)) {
          const paths = arr.map(uriToLocalPath).filter(Boolean);
          if (paths.length > 0) res.set(cid, paths);
        }
      } catch {}
    }
  } catch {}

  return res;
}

function filterCandidatesByWorkspace(cands, targetDir) {
  const normTarget = normalizeWsPath(targetDir);
  if (!normTarget) return [];
  return cands.filter((c) => (c.normalizedWorkspaces || []).some((nw) => nw === normTarget));
}

function findMainCandidates(appDataDir, agyBin = "") {
  const brainDir = path.join(appDataDir, "brain");
  if (!fs.existsSync(brainDir)) return [];
  const metaMap = getAgyMetaMap(agyBin);
  const raw = [];
  for (const dirent of fs.readdirSync(brainDir, { withFileTypes: true })) {
    if (!dirent.isDirectory()) continue;
    const artDir = path.join(brainDir, dirent.name);
    const tPath = path.join(artDir, ".system_generated", "logs", "transcript.jsonl");
    if (!fs.existsSync(tPath)) continue;
    try {
      const st = fs.statSync(tPath);
      raw.push({ mtime: st.mtimeMs, conversationId: dirent.name, artifactDir: artDir, transcriptPath: tPath });
    } catch {}
  }
  raw.sort((a, b) => b.mtime - a.mtime);
  const mains = [];
  for (const c of raw.slice(0, 40)) {
    try {
      const fd = fs.openSync(c.transcriptPath, "r");
      const buf = Buffer.alloc(16384);
      const n = fs.readSync(fd, buf, 0, 16384, 0);
      fs.closeSync(fd);
      const headLines = buf.subarray(0, n).toString("utf8").split(/\r?\n/).slice(0, 6);
      const headBlob = headLines.join("\n");
      if (headBlob.includes("Independent Q&A Fork of Main Conversation")) continue;
      const hasUserExplicit = headLines.some(
        (l) => l.includes('"source":"USER_EXPLICIT"') && l.includes('"type":"USER_INPUT"')
      );
      if (!hasUserExplicit) continue;
    } catch {
      continue;
    }
    const info = metaMap.get(c.conversationId) || {};
    const prev = getPreviewSnippet(c.transcriptPath);
    let title = info.title || "";
    if (!title || title === "(untitled)") title = prev.firstUser || c.conversationId.slice(0, 8);
    mains.push({
      conversationId: c.conversationId,
      artifactDir: c.artifactDir,
      transcriptPath: c.transcriptPath,
      status: info.status || "unknown",
      title,
      age: formatRelAge(c.mtime),
      snippet: prev.lastSnippet,
      workspacePaths: [],
      normalizedWorkspaces: [],
      primaryWorkspace: "",
    });
    if (mains.length >= 12) break;
  }
  if (mains.length > 0) {
    const wsMap = getWorkspaceMap(appDataDir, mains.map((m) => m.conversationId));
    for (const m of mains) {
      const paths = wsMap.get(m.conversationId) || [];
      if (paths.length > 0) {
        m.workspacePaths = paths;
        m.normalizedWorkspaces = paths.map(normalizeWsPath).filter(Boolean);
        m.primaryWorkspace = paths[0];
      }
    }
  }
  const active = mains.filter((m) => m.status === "active");
  return active.length > 0 ? active : mains;
}

function findLatestMainConversation(appDataDir, agyBin = "") {
  const cands = findMainCandidates(appDataDir, agyBin);
  return cands[0] || {};
}

function cmdPickMainSh(appDataDir, agyBin, noPrompt, targetDir = "") {
  const allCands = findMainCandidates(appDataDir, agyBin);
  if (allCands.length === 0) {
    emitShVars({ ORIG_CONV_ID: "", ARTIFACT_DIR: "", TRANSCRIPT_PATH: "", QA_CANCELED: "0" });
    return;
  }
  let cands = allCands;
  let filteredWs = "";
  if (allCands.length > 1 && targetDir) {
    const wsMatches = filterCandidatesByWorkspace(allCands, targetDir);
    if (wsMatches.length > 0) {
      cands = wsMatches;
      filteredWs = wsMatches[0].primaryWorkspace || targetDir;
    }
  }

  let chosen = cands[0];
  if (cands.length > 1 && !noPrompt) {
    let current = cands;
    let showingFiltered = Boolean(filteredWs) && allCands.length > cands.length;
    while (true) {
      const show = current.slice(0, 6);
      if (showingFiltered) {
        process.stderr.write(
          `\nMultiple active sessions in ${filteredWs} (${show.length}). Choose one (Enter = [1], a = all paths, q = cancel):\n\n`
        );
      } else {
        process.stderr.write(
          `\nMultiple active main sessions detected (${show.length}). Choose one to fork (Enter = [1], q = cancel):\n\n`
        );
      }
      show.forEach((c, idx) => {
        process.stderr.write(`  [${idx + 1}] (${c.age}) ${c.title}  [${c.conversationId.slice(0, 8)}]\n`);
        if (c.primaryWorkspace) process.stderr.write(`      Path:   ${c.primaryWorkspace}\n`);
        if (c.snippet) process.stderr.write(`      Latest: ${c.snippet}\n`);
      });
      process.stderr.write(
        showingFiltered
          ? `\nSelect [1-${show.length}], a=all, q=cancel (default 1): `
          : `\nSelect [1-${show.length}] (default 1): `
      );
      let choice = "";
      try {
        const fd = fs.openSync("/dev/tty", "r");
        const b = Buffer.alloc(64);
        const n = fs.readSync(fd, b, 0, 64, null);
        fs.closeSync(fd);
        choice = b.subarray(0, n).toString("utf8").trim();
      } catch {
        try {
          choice = fs.readFileSync(0, "utf8").split(/\r?\n/)[0].trim();
        } catch {}
      }
      if (choice.toLowerCase() === "q") {
        emitShVars({ QA_CANCELED: "1" });
        return;
      }
      if (showingFiltered && choice.toLowerCase() === "a") {
        current = allCands;
        showingFiltered = false;
        continue;
      }
      const num = Number.parseInt(choice, 10);
      chosen = !Number.isNaN(num) && num >= 1 && num <= show.length ? show[num - 1] : show[0];
      break;
    }
  }
  const outVars = {
    QA_CANCELED: "0",
    ORIG_CONV_ID: chosen.conversationId,
    ARTIFACT_DIR: chosen.artifactDir,
    TRANSCRIPT_PATH: chosen.transcriptPath,
  };
  if (chosen.primaryWorkspace && fs.existsSync(chosen.primaryWorkspace)) {
    outVars.WORK_DIR = chosen.primaryWorkspace;
  }
  emitShVars(outVars);
}

function cmdSessionStart() {
  const ctxFile = process.env.AGY_QA_CONTEXT_FILE || "";
  if (!ctxFile || !fs.existsSync(ctxFile)) {
    console.log("{}");
    return;
  }

  try {
    const rawStdin = fs.readFileSync(0, "utf8").replace(/^\uFEFF/, "");
    if (rawStdin.trim()) {
      const payload = JSON.parse(rawStdin);
      const convId = String(payload.conversationId || "").trim();
      if (convId) fs.writeFileSync(`${ctxFile}.convid`, convId, "utf8");
    }
  } catch {}

  const marker = `${ctxFile}.loaded`;
  if (fs.existsSync(marker)) {
    console.log("{}");
    return;
  }

  try {
    const content = fs.readFileSync(ctxFile, "utf8");
    if (!content.trim()) {
      console.log("{}");
      return;
    }
    fs.writeFileSync(marker, new Date().toISOString(), "utf8");
    console.log(JSON.stringify({ injectSteps: [{ systemMessage: { systemMessage: content } }] }));
  } catch {
    console.log("{}");
  }
}

function shQuote(val) {
  return "'" + String(val ?? "").replace(/'/g, "'\\''") + "'";
}

function emitShVars(obj) {
  for (const [k, rawV] of Object.entries(obj)) {
    const v = typeof rawV === "boolean" ? (rawV ? "1" : "0") : rawV;
    console.log(`${k}=${shQuote(v)}`);
  }
}

function cmdParseHook(payloadFile, asSh) {
  const pass = () => {
    if (asSh) emitShVars({ QA_ACTION: "passthrough" });
    else console.log(JSON.stringify({ action: "passthrough" }));
  };

  if (!payloadFile || !fs.existsSync(payloadFile)) {
    pass();
    return;
  }
  let payload;
  try {
    payload = JSON.parse(fs.readFileSync(payloadFile, "utf8"));
  } catch {
    pass();
    return;
  } finally {
    try {
      fs.unlinkSync(payloadFile);
    } catch {}
  }

  if (payload.invocationNum !== undefined && Number(payload.invocationNum) > 0) {
    pass();
    return;
  }

  const qaArgs = parseQaArgs(payload.lastUserInput);
  if (!qaArgs) {
    pass();
    return;
  }

  const origConvId = String(payload.conversationId || "");
  const transcriptPath = String(payload.transcriptPath || "");
  const artifactDir = String(payload.artifactDirectoryPath || "");
  const cwd = String(payload.cwd || "");
  const initSteps = String(payload.initialNumSteps ?? "");

  if (!qaArgs.installHotkey && !qaArgs.uninstallHotkey) {
    const turnKey = `${origConvId}::${initSteps}`;
    const dedupeDir = artifactDir
      ? path.join(artifactDir, "scratch")
      : path.join(process.env.TMPDIR || "/tmp", "agy-qa-fork");
    fs.mkdirSync(dedupeDir, { recursive: true });
    const dedupeFile = path.join(dedupeDir, "qa-last-turn.txt");
    if (fs.existsSync(dedupeFile)) {
      try {
        if (fs.readFileSync(dedupeFile, "utf8").trim() === turnKey) {
          pass();
          return;
        }
      } catch {}
    }
    fs.writeFileSync(dedupeFile, turnKey, "utf8");
  }

  if (asSh) {
    emitShVars({
      QA_ACTION: "run",
      ORIG_CONV_ID: origConvId,
      TRANSCRIPT_PATH: transcriptPath,
      ARTIFACT_DIR: artifactDir,
      WORK_DIR: cwd,
      NEW_WINDOW: qaArgs.newWindow,
      NO_REMOTE_CONTROL: qaArgs.noRemoteControl,
      KEEP_SESSION: qaArgs.keep,
      INSTALL_HOTKEY: qaArgs.installHotkey,
      UNINSTALL_HOTKEY: qaArgs.uninstallHotkey,
      HOTKEY_COMBO: qaArgs.hotkey,
      MODEL_ARG: qaArgs.model,
      INITIAL_QUESTION: qaArgs.question,
    });
    return;
  }

  console.log(
    JSON.stringify({
      action: "run",
      conversationId: origConvId,
      transcriptPath,
      artifactDir,
      cwd,
      ...qaArgs,
    })
  );
}

const cmd = process.argv[2];
if (cmd === "session-start") {
  cmdSessionStart();
} else if (cmd === "parse-hook") {
  cmdParseHook(process.argv[3] || "", false);
} else if (cmd === "parse-hook-sh") {
  cmdParseHook(process.argv[3] || "", true);
} else if (cmd === "build-handoff") {
  const [outFile, transcriptFile, origConvId, workDir, artifactDir, question] = process.argv.slice(3, 9);
  const text = buildHandoff(transcriptFile, origConvId, workDir, artifactDir, question);
  fs.mkdirSync(path.dirname(outFile), { recursive: true });
  fs.writeFileSync(outFile, text, "utf8");
  console.log(String(text.length));
} else if (cmd === "find-latest") {
  console.log(JSON.stringify(findLatestMainConversation(process.argv[3] || "")));
} else if (cmd === "find-latest-sh") {
  const res = findLatestMainConversation(process.argv[3] || "");
  emitShVars({
    ORIG_CONV_ID: res.conversationId || "",
    ARTIFACT_DIR: res.artifactDir || "",
    TRANSCRIPT_PATH: res.transcriptPath || "",
  });
} else if (cmd === "pick-main-sh") {
  cmdPickMainSh(
    process.argv[3] || "",
    process.argv[4] || "",
    (process.argv[5] || "0") === "1",
    process.argv[6] || ""
  );
} else if (cmd === "terminate-json") {
  const message = process.argv[3] || "";
  console.log(
    JSON.stringify({
      injectSteps: [{ systemMessage: { systemMessage: message } }],
      terminationBehavior: "terminate",
    })
  );
} else {
  process.exit(1);
}
