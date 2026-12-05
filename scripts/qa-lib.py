#!/usr/bin/env python3
"""Cross-platform zero-dependency helper for qa-fork on macOS and Linux."""

import json
import os
import re
import shlex
import sys
from datetime import datetime, timezone
from pathlib import Path


def parse_qa_args(raw_input: str):
    clean = (raw_input or "").strip()
    m = re.search(r"(?s)<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", clean)
    if m:
        clean = m.group(1).strip()

    m = re.match(r"(?is)^/qa(?:\s+(.*))?$", clean)
    if not m:
        return None

    rest = (m.group(1) or "").strip()
    parsed = {
        "newWindow": False,
        "noRemoteControl": False,
        "keep": False,
        "installHotkey": False,
        "uninstallHotkey": False,
        "hotkey": "",
        "model": "",
        "question": "",
    }
    if rest:
        try:
            tokens = shlex.split(rest)
        except ValueError:
            tokens = rest.split()
        q_parts = []
        i = 0
        while i < len(tokens):
            t = tokens[i]
            if t == "--new-window":
                parsed["newWindow"] = True
            elif t == "--no-remote-control":
                parsed["noRemoteControl"] = True
            elif t == "--keep":
                parsed["keep"] = True
            elif t == "--install-hotkey":
                parsed["installHotkey"] = True
            elif t == "--uninstall-hotkey":
                parsed["uninstallHotkey"] = True
            elif t == "--key" and i + 1 < len(tokens):
                i += 1
                parsed["hotkey"] = tokens[i]
            elif t == "--model" and i + 1 < len(tokens):
                i += 1
                parsed["model"] = tokens[i]
            else:
                q_parts.append(t)
            i += 1
        parsed["question"] = " ".join(q_parts).strip()
    return parsed


def format_ask_question(tc: dict) -> str:
    args = tc.get("args") or {}
    if not isinstance(args, dict):
        return ""
    raw_q = args.get("questions")
    if raw_q is None:
        return ""
    q_list = raw_q
    for _ in range(2):
        if isinstance(q_list, str):
            try:
                q_list = json.loads(q_list)
            except Exception:
                break
    if isinstance(q_list, str):
        return q_list.strip()
    if not isinstance(q_list, list):
        return ""
    lines = []
    for idx, q in enumerate(q_list, 1):
        if not isinstance(q, dict):
            continue
        q_text = str(q.get("question") or "").strip()
        if not q_text:
            continue
        suffix = " *(multi-select)*" if q.get("is_multi_select") else ""
        lines.append(f"**Q{idx}**: {q_text}{suffix}")
        opts = q.get("options") or []
        if isinstance(opts, list):
            for o in opts:
                lines.append(f"- {o}")
    return "\n".join(lines).strip()


def build_handoff(transcript_file: str, orig_conv_id: str, work_dir: str, artifact_dir: str, user_question: str) -> str:
    max_chars = 55000
    turns = []
    touched_files = set()

    if transcript_file and os.path.isfile(transcript_file):
        with open(transcript_file, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    entry = json.loads(line)
                except Exception:
                    continue
                etype = str(entry.get("type") or "")
                step_idx = entry.get("step_index", "")
                raw_content = entry.get("content")
                if raw_content is None:
                    raw_content = ""
                if not isinstance(raw_content, str):
                    raw_content = json.dumps(raw_content, ensure_ascii=False)

                if etype == "USER_INPUT":
                    text = raw_content
                    m = re.search(r"(?s)<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", text)
                    if m:
                        text = m.group(1).strip()
                    else:
                        text = re.sub(r"(?s)<ADDITIONAL_METADATA>.*?</ADDITIONAL_METADATA>", "", text).strip()
                    if re.match(r"(?is)^/qa(\s|$)", text):
                        continue
                    if text:
                        turns.append(f"### User (Step {step_idx})\n{text}")
                elif etype == "PLANNER_RESPONSE":
                    text = raw_content.strip()
                    if text:
                        turns.append(f"### Assistant (Step {step_idx})\n{text}")
                    for tc in entry.get("tool_calls") or []:
                        if not isinstance(tc, dict):
                            continue
                        tc_name = str(tc.get("name") or "")
                        if tc_name == "ask_question":
                            qf = format_ask_question(tc)
                            if qf:
                                turns.append(f"### Assistant Question (Step {step_idx}, ask_question)\n{qf}")
                        elif tc_name in ("write_file", "edit_file"):
                            tc_args = tc.get("args") or {}
                            if isinstance(tc_args, dict) and tc_args.get("Path"):
                                raw_p = tc_args["Path"]
                                if isinstance(raw_p, str):
                                    try:
                                        dec = json.loads(raw_p)
                                        if isinstance(dec, str):
                                            raw_p = dec
                                    except Exception:
                                        pass
                                    touched_files.add(raw_p)
                elif etype == "GENERIC":
                    if re.search(r"(?:write_file|edit_file)", raw_content):
                        pm = re.search(r'"Path"\s*:\s*"([^"]+)"', raw_content)
                        if pm:
                            touched_files.add(pm.group(1).replace("\\\\", "\\"))

    selected = []
    if turns:
        budget = max_chars
        first = turns[0]
        if len(turns) == 1:
            if len(first) > budget:
                first = first[:budget] + "\n...[truncated]"
            selected.append(first)
        else:
            first_cap = min(len(first), 8000)
            first_chunk = first[:first_cap] + "\n...[truncated]" if len(first) > first_cap else first
            budget -= len(first_chunk)

            tail = []
            omitted = 0
            for idx in range(len(turns) - 1, 0, -1):
                item = turns[idx]
                if len(item) <= budget:
                    tail.insert(0, item)
                    budget -= len(item) + 4
                else:
                    omitted = idx
                    break
            selected.append(first_chunk)
            if omitted > 0:
                selected.append(
                    f"*(... {omitted} earlier turns omitted for brevity; full history available in `transcript.jsonl` below ...)*"
                )
            selected.extend(tail)

    transcript_full = ""
    if transcript_file:
        transcript_full = str(Path(transcript_file).parent / "transcript_full.jsonl")

    files_section = ""
    if touched_files:
        file_lines = "\n".join(f"- `{p}`" for p in sorted(touched_files))
        files_section = f"\n## Files Touched in Main Conversation\n{file_lines}\n"

    history_body = (
        "\n\n".join(selected)
        if selected
        else "*(No prior messages found in transcript; inspect `transcript.jsonl` directly if needed.)*"
    )

    if user_question:
        opening = (
            "## Note on User's Focus\n"
            "The user invoked `/qa` with this initial question in mind:\n"
            f"{user_question}"
        )
    else:
        opening = (
            "## Ready for Follow-Up Q&A\n"
            "The user is now asking follow-up questions about the main conversation above. "
            "Answer directly and concisely based on this context (and read workspace files or `transcript.jsonl` only if extra detail is needed)."
        )

    brain_root = str(Path(artifact_dir).parent) if artifact_dir else ""

    return (
        "# Independent Q&A Fork of Main Conversation (Injected Session Context)\n\n"
        "## Role & Rules\n"
        "You are an independent, lightweight **read-only Q&A companion** forked from an active main Antigravity conversation "
        "so the user can ask unlimited follow-up questions without affecting the main session.\n"
        "- You ALREADY have the main conversation's history below - never ask the user \"what conversation/file are you referring to?\" when the answer is in the history or source files below.\n"
        f"- **Live Updates & New Subagents**: The history below is a snapshot taken when this Q&A session opened. Whenever the user asks about newer turns, latest progress, or newly spawned subagents not shown below, immediately read the tail of `Compact Transcript` (`transcript.jsonl`) to check the live main conversation; if it shows a subagent `conversationId` (e.g. from `invoke_subagent`), also read `{brain_root}/<subagent-id>/.system_generated/logs/transcript.jsonl` to inspect that subagent's live progress.\n"
        "- Stay **read-only** by default: you may read workspace files, artifacts, and the source transcripts below if needed, but do **not** edit files or run mutating commands unless the user explicitly asks.\n"
        "- Answer concisely in the same language the user used in the conversation below.\n\n"
        "## Source Conversation Reference\n"
        f"- **Original Conversation ID**: `{orig_conv_id}`\n"
        f"- **Workspace Directory**: `{work_dir}`\n"
        f"- **Artifacts Directory**: `{artifact_dir}`\n"
        f"- **Compact Transcript**: `{transcript_file}`\n"
        f"- **Full Transcript**: `{transcript_full}`\n"
        f"{files_section}\n"
        "## Original Conversation History\n"
        f"{history_body}\n\n"
        "---\n"
        f"{opening}\n"
    )


def get_agy_meta_map(agy_bin: str) -> dict:
    import subprocess
    meta = {}
    if not agy_bin:
        return meta
    try:
        out = subprocess.check_output([agy_bin, "conversations", "list", "--limit", "0"], stderr=subprocess.DEVNULL, text=True, timeout=5)
        for line in out.splitlines():
            m = re.match(r"^\s*([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\s+\S+\s+\S+\s+\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}\s+(\S+)\s+(.*)$", line)
            if m:
                meta[m.group(1)] = {"status": m.group(2).strip().lower(), "title": m.group(3).strip()}
    except Exception:
        pass
    return meta


def get_preview_snippet(t_path: str):
    first_user = ""
    last_snippet = ""
    try:
        with open(t_path, "r", encoding="utf-8", errors="replace") as f:
            lines = f.read().splitlines()
        for line in lines[:10]:
            if '"type":"USER_INPUT"' in line:
                try:
                    c = str(json.loads(line).get("content") or "")
                    m = re.search(r"(?s)<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", c)
                    if m:
                        c = m.group(1).strip()
                    c = re.sub(r"\s+", " ", c).strip()
                    first_user = (c[:70] + "...") if len(c) > 70 else c
                    break
                except Exception:
                    pass
        for line in reversed(lines):
            if '"type":"PLANNER_RESPONSE"' in line:
                try:
                    o = json.loads(line)
                    c = str(o.get("content") or "").strip()
                    if c:
                        s = re.sub(r"\s+", " ", c).strip()
                        last_snippet = (s[:75] + "...") if len(s) > 75 else s
                        break
                    for tc in o.get("tool_calls") or []:
                        if isinstance(tc, dict) and tc.get("name") == "ask_question":
                            qf = re.sub(r"\s+", " ", format_ask_question(tc)).strip()
                            if qf:
                                last_snippet = "[Choice] " + ((qf[:75] + "...") if len(qf) > 75 else qf)
                                break
                    if last_snippet:
                        break
                except Exception:
                    pass
            elif '"type":"USER_INPUT"' in line:
                try:
                    c = str(json.loads(line).get("content") or "")
                    m = re.search(r"(?s)<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", c)
                    if m:
                        c = m.group(1).strip()
                    c = re.sub(r"\s+", " ", c).strip()
                    if c and not re.match(r"(?is)^/qa(\s|$)", c):
                        last_snippet = "User: " + ((c[:75] + "...") if len(c) > 75 else c)
                        break
                except Exception:
                    pass
    except OSError:
        pass
    return first_user, (last_snippet or first_user)


def format_rel_age(mtime: float) -> str:
    sec = max(1, int(datetime.now(timezone.utc).timestamp() - mtime))
    if sec < 60:
        return f"{sec}s ago"
    if sec < 3600:
        return f"{sec // 60}m ago"
    if sec < 86400:
        return f"{sec // 3600}h ago"
    return f"{sec // 86400}d ago"


def uri_to_local_path(uri: str) -> str:
    if not uri:
        return ""
    raw = str(uri).strip()
    if not raw.startswith("file://"):
        return raw
    from urllib.parse import unquote, urlparse
    parsed = urlparse(raw)
    p = unquote(parsed.path or "")
    # Windows file:///C:/... arrives as /C:/...
    if len(p) >= 3 and p[0] == "/" and p[2] == ":":
        p = p[1:]
    return p


def normalize_ws_path(p: str) -> str:
    if not p:
        return ""
    s = str(p).strip().replace("\\", "/")
    while len(s) > 1 and s.endswith("/") and not (len(s) == 3 and s[1] == ":"):
        s = s[:-1]
    if os.name == "nt" or (len(s) >= 2 and s[1] == ":"):
        s = s.lower()
    return s


def get_workspace_map(app_data_dir: str, conv_ids: list) -> dict:
    res = {}
    if not app_data_dir or not conv_ids:
        return res
    db_path = Path(app_data_dir) / "conversation_summaries.db"
    if not db_path.is_file():
        return res
    try:
        import sqlite3
        con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=2.0)
        cur = con.cursor()
        q = (
            "SELECT conversation_id, workspace_uris FROM conversation_summaries "
            "WHERE conversation_id IN (" + ",".join("?" for _ in conv_ids) + ")"
        )
        for cid, raw_uris in cur.execute(q, conv_ids):
            try:
                arr = json.loads(raw_uris or "[]")
                if isinstance(arr, list):
                    paths = [uri_to_local_path(u) for u in arr if u]
                    paths = [p for p in paths if p]
                    if paths:
                        res[cid] = paths
            except Exception:
                pass
        con.close()
    except Exception:
        pass
    return res


def filter_candidates_by_workspace(cands: list, target_dir: str) -> list:
    norm_target = normalize_ws_path(target_dir)
    if not norm_target:
        return []
    matched = []
    for c in cands:
        if any(nw == norm_target for nw in c.get("normalizedWorkspaces") or []):
            matched.append(c)
    return matched


def find_main_candidates(app_data_dir: str, agy_bin: str = ""):
    brain_dir = Path(app_data_dir) / "brain"
    if not brain_dir.is_dir():
        return []
    meta_map = get_agy_meta_map(agy_bin)
    raw = []
    for child in brain_dir.iterdir():
        if not child.is_dir():
            continue
        t_path = child / ".system_generated" / "logs" / "transcript.jsonl"
        if t_path.is_file():
            try:
                raw.append((t_path.stat().st_mtime, child.name, str(child), str(t_path)))
            except OSError:
                continue
    raw.sort(key=lambda x: x[0], reverse=True)
    mains = []
    for mtime, conv_id, art_dir, t_path in raw[:40]:
        try:
            with open(t_path, "r", encoding="utf-8", errors="replace") as f:
                head_lines = [f.readline() for _ in range(6)]
            head_blob = "".join(head_lines)
            if "Independent Q&A Fork of Main Conversation" in head_blob:
                continue
            has_user_explicit = any('"source":"USER_EXPLICIT"' in l and '"type":"USER_INPUT"' in l for l in head_lines)
            if not has_user_explicit:
                continue
        except OSError:
            continue
        info = meta_map.get(conv_id, {})
        first_user, last_snippet = get_preview_snippet(t_path)
        title = info.get("title") or ""
        if not title or title == "(untitled)":
            title = first_user or conv_id[:8]
        mains.append({
            "conversationId": conv_id,
            "artifactDir": art_dir,
            "transcriptPath": t_path,
            "status": info.get("status", "unknown"),
            "title": title,
            "age": format_rel_age(mtime),
            "snippet": last_snippet,
            "workspacePaths": [],
            "normalizedWorkspaces": [],
            "primaryWorkspace": "",
        })
        if len(mains) >= 12:
            break
    if mains:
        ws_map = get_workspace_map(app_data_dir, [m["conversationId"] for m in mains])
        for m in mains:
            paths = ws_map.get(m["conversationId"], [])
            if paths:
                m["workspacePaths"] = paths
                m["normalizedWorkspaces"] = [normalize_ws_path(p) for p in paths if normalize_ws_path(p)]
                m["primaryWorkspace"] = paths[0]
    active = [c for c in mains if c["status"] == "active"]
    return active if active else mains


def find_latest_main_conversation(app_data_dir: str, agy_bin: str = ""):
    cands = find_main_candidates(app_data_dir, agy_bin)
    return cands[0] if cands else None


def cmd_pick_main_sh(app_data_dir: str, agy_bin: str, no_prompt: bool, target_dir: str = ""):
    all_cands = find_main_candidates(app_data_dir, agy_bin)
    if not all_cands:
        emit_sh_vars({"ORIG_CONV_ID": "", "ARTIFACT_DIR": "", "TRANSCRIPT_PATH": "", "QA_CANCELED": "0"})
        return

    cands = all_cands
    filtered_ws = ""
    if len(all_cands) > 1 and target_dir:
        ws_matches = filter_candidates_by_workspace(all_cands, target_dir)
        if ws_matches:
            cands = ws_matches
            filtered_ws = ws_matches[0].get("primaryWorkspace") or target_dir

    chosen = cands[0]
    if len(cands) > 1 and not no_prompt:
        current = cands
        showing_filtered = bool(filtered_ws) and len(all_cands) > len(cands)
        while True:
            show = current[:6]
            if showing_filtered:
                sys.stderr.write(
                    f"\nMultiple active sessions in {filtered_ws} ({len(show)}). "
                    "Choose one (Enter = [1], a = all paths, q = cancel):\n\n"
                )
            else:
                sys.stderr.write(
                    f"\nMultiple active main sessions detected ({len(show)}). "
                    "Choose one to fork (Enter = [1], q = cancel):\n\n"
                )
            for idx, c in enumerate(show, 1):
                sys.stderr.write(f"  [{idx}] ({c['age']}) {c['title']}  [{c['conversationId'][:8]}]\n")
                if c.get("primaryWorkspace"):
                    sys.stderr.write(f"      Path:   {c['primaryWorkspace']}\n")
                if c.get("snippet"):
                    sys.stderr.write(f"      Latest: {c['snippet']}\n")
            prompt_lbl = f"\nSelect [1-{len(show)}], a=all, q=cancel (default 1): " if showing_filtered else f"\nSelect [1-{len(show)}] (default 1): "
            sys.stderr.write(prompt_lbl)
            sys.stderr.flush()
            choice = ""
            try:
                with open("/dev/tty", "r", encoding="utf-8", errors="replace") as tty:
                    choice = tty.readline().strip()
            except OSError:
                try:
                    choice = sys.stdin.readline().strip()
                except Exception:
                    choice = ""
            if choice.lower() == "q":
                emit_sh_vars({"QA_CANCELED": "1"})
                return
            if showing_filtered and choice.lower() == "a":
                current = all_cands
                showing_filtered = False
                continue
            if choice.isdigit() and 1 <= int(choice) <= len(show):
                chosen = show[int(choice) - 1]
            else:
                chosen = show[0]
            break

    out_vars = {
        "QA_CANCELED": "0",
        "ORIG_CONV_ID": chosen["conversationId"],
        "ARTIFACT_DIR": chosen["artifactDir"],
        "TRANSCRIPT_PATH": chosen["transcriptPath"],
    }
    if chosen.get("primaryWorkspace") and os.path.isdir(chosen["primaryWorkspace"]):
        out_vars["WORK_DIR"] = chosen["primaryWorkspace"]
    emit_sh_vars(out_vars)


def cmd_session_start():
    ctx_file = os.environ.get("AGY_QA_CONTEXT_FILE", "")
    if not ctx_file or not os.path.isfile(ctx_file):
        print("{}")
        return

    try:
        raw_stdin = sys.stdin.read().lstrip("\ufeff")
        if raw_stdin.strip():
            payload = json.loads(raw_stdin)
            conv_id = str(payload.get("conversationId") or "").strip()
            if conv_id:
                with open(ctx_file + ".convid", "w", encoding="utf-8") as f:
                    f.write(conv_id)
    except Exception:
        pass

    marker = ctx_file + ".loaded"
    if os.path.exists(marker):
        print("{}")
        return

    try:
        with open(ctx_file, "r", encoding="utf-8", errors="replace") as f:
            content = f.read()
        if not content.strip():
            print("{}")
            return
        with open(marker, "w", encoding="utf-8") as f:
            f.write(datetime.now(timezone.utc).isoformat())
        resp = {"injectSteps": [{"systemMessage": {"systemMessage": content}}]}
        print(json.dumps(resp, ensure_ascii=False))
    except Exception:
        print("{}")


def sh_quote(val: str) -> str:
    return "'" + str(val).replace("'", "'\\''") + "'"


def emit_sh_vars(data: dict):
    for k, v in data.items():
        if isinstance(v, bool):
            v = "1" if v else "0"
        print(f"{k}={sh_quote(v)}")


def cmd_parse_hook(payload_file: str, as_sh: bool = False):
    if not payload_file or not os.path.isfile(payload_file):
        if as_sh:
            emit_sh_vars({"QA_ACTION": "passthrough"})
        else:
            print(json.dumps({"action": "passthrough"}))
        return
    try:
        with open(payload_file, "r", encoding="utf-8", errors="replace") as f:
            payload = json.load(f)
    except Exception:
        if as_sh:
            emit_sh_vars({"QA_ACTION": "passthrough"})
        else:
            print(json.dumps({"action": "passthrough"}))
        return
    finally:
        try:
            os.remove(payload_file)
        except OSError:
            pass

    inv_num = payload.get("invocationNum")
    if inv_num is not None and int(inv_num) > 0:
        if as_sh:
            emit_sh_vars({"QA_ACTION": "passthrough"})
        else:
            print(json.dumps({"action": "passthrough"}))
        return

    qa_args = parse_qa_args(str(payload.get("lastUserInput") or ""))
    if qa_args is None:
        if as_sh:
            emit_sh_vars({"QA_ACTION": "passthrough"})
        else:
            print(json.dumps({"action": "passthrough"}))
        return

    orig_conv_id = str(payload.get("conversationId") or "")
    transcript_path = str(payload.get("transcriptPath") or "")
    artifact_dir = str(payload.get("artifactDirectoryPath") or "")
    cwd = str(payload.get("cwd") or "")
    init_steps = str(payload.get("initialNumSteps") or "")

    # Dedupe unless hotkey install/uninstall
    if not qa_args["installHotkey"] and not qa_args["uninstallHotkey"]:
        turn_key = f"{orig_conv_id}::{init_steps}"
        dedupe_dir = os.path.join(artifact_dir, "scratch") if artifact_dir else os.path.join(os.environ.get("TMPDIR", "/tmp"), "agy-qa-fork")
        os.makedirs(dedupe_dir, exist_ok=True)
        dedupe_file = os.path.join(dedupe_dir, "qa-last-turn.txt")
        if os.path.isfile(dedupe_file):
            try:
                if Path(dedupe_file).read_text(encoding="utf-8").strip() == turn_key:
                    if as_sh:
                        emit_sh_vars({"QA_ACTION": "passthrough"})
                    else:
                        print(json.dumps({"action": "passthrough"}))
                    return
            except OSError:
                pass
        Path(dedupe_file).write_text(turn_key, encoding="utf-8")

    if as_sh:
        emit_sh_vars({
            "QA_ACTION": "run",
            "ORIG_CONV_ID": orig_conv_id,
            "TRANSCRIPT_PATH": transcript_path,
            "ARTIFACT_DIR": artifact_dir,
            "WORK_DIR": cwd,
            "NEW_WINDOW": qa_args["newWindow"],
            "NO_REMOTE_CONTROL": qa_args["noRemoteControl"],
            "KEEP_SESSION": qa_args["keep"],
            "INSTALL_HOTKEY": qa_args["installHotkey"],
            "UNINSTALL_HOTKEY": qa_args["uninstallHotkey"],
            "HOTKEY_COMBO": qa_args["hotkey"],
            "MODEL_ARG": qa_args["model"],
            "INITIAL_QUESTION": qa_args["question"],
        })
        return

    out = {
        "action": "run",
        "conversationId": orig_conv_id,
        "transcriptPath": transcript_path,
        "artifactDir": artifact_dir,
        "cwd": cwd,
        **qa_args,
    }
    print(json.dumps(out, ensure_ascii=False))


def cmd_build_handoff(args):
    out_file, transcript_file, orig_conv_id, work_dir, artifact_dir, question = args
    text = build_handoff(transcript_file, orig_conv_id, work_dir, artifact_dir, question)
    os.makedirs(os.path.dirname(out_file), exist_ok=True)
    with open(out_file, "w", encoding="utf-8") as f:
        f.write(text)
    print(len(text))


def cmd_find_latest(app_data_dir: str, as_sh: bool = False):
    res = find_latest_main_conversation(app_data_dir) or {}
    if as_sh:
        emit_sh_vars({
            "ORIG_CONV_ID": res.get("conversationId", ""),
            "ARTIFACT_DIR": res.get("artifactDir", ""),
            "TRANSCRIPT_PATH": res.get("transcriptPath", ""),
        })
    else:
        print(json.dumps(res, ensure_ascii=False))


def cmd_terminate_json(message: str):
    resp = {
        "injectSteps": [{"systemMessage": {"systemMessage": message}}],
        "terminationBehavior": "terminate",
    }
    print(json.dumps(resp, ensure_ascii=False))


def main():
    if len(sys.argv) < 2:
        sys.exit(1)
    cmd = sys.argv[1]
    if cmd == "session-start":
        cmd_session_start()
    elif cmd == "parse-hook":
        cmd_parse_hook(sys.argv[2] if len(sys.argv) > 2 else "", as_sh=False)
    elif cmd == "parse-hook-sh":
        cmd_parse_hook(sys.argv[2] if len(sys.argv) > 2 else "", as_sh=True)
    elif cmd == "build-handoff":
        cmd_build_handoff(sys.argv[2:8])
    elif cmd == "find-latest":
        cmd_find_latest(sys.argv[2], as_sh=False)
    elif cmd == "find-latest-sh":
        cmd_find_latest(sys.argv[2], as_sh=True)
    elif cmd == "pick-main-sh":
        cmd_pick_main_sh(
            sys.argv[2] if len(sys.argv) > 2 else "",
            sys.argv[3] if len(sys.argv) > 3 else "",
            (sys.argv[4] if len(sys.argv) > 4 else "0") == "1",
            sys.argv[5] if len(sys.argv) > 5 else "",
        )
    elif cmd == "terminate-json":
        cmd_terminate_json(sys.argv[2] if len(sys.argv) > 2 else "")
    else:
        sys.exit(1)


if __name__ == "__main__":
    main()
