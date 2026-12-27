import argparse
import asyncio
import json
import os
import sys
import time
import uuid


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def _clarify_choices(raw):
    if not isinstance(raw, list):
        return []
    out = []
    for item in raw:
        if isinstance(item, str):
            out.append(item)
        elif isinstance(item, dict):
            value = item.get("label") or item.get("text") or item.get("value") or item.get("title")
            if isinstance(value, str):
                out.append(value)
    return out


def _choices(raw):
    if not isinstance(raw, list) or not raw:
        return ["once", "session", "always", "deny"]
    out = []
    for item in raw:
        if isinstance(item, str):
            out.append(item)
        elif isinstance(item, dict):
            value = item.get("id") or item.get("value") or item.get("choice") or item.get("name")
            if isinstance(value, str):
                out.append(value)
    return out or ["once", "session", "always", "deny"]


def _summary_lines(result):
    lines = []
    if isinstance(result.get("lines"), list):
        lines.extend(str(x) for x in result["lines"] if x is not None)
    summary = result.get("summary")
    if isinstance(summary, dict):
        for key in ("headline", "token_line", "note"):
            value = summary.get(key)
            if value:
                lines.append(str(value))
    elif isinstance(summary, str) and summary:
        lines.append(summary)
    if not lines:
        lines.append(json.dumps(result, ensure_ascii=False))
    return "\n".join(lines)


def _emit_cursor(epoch, sequence):
    if isinstance(epoch, str) and epoch and isinstance(sequence, int) and sequence >= 0:
        emit({"event": "replay.cursor", "replay_epoch": epoch, "last_sequence": sequence})


def _translate_event(ev_type, payload, sid):
    """Map one gateway event frame to bridge events; second value is True on a terminal frame."""
    out = []
    terminal = False
    if ev_type == "message.delta":
        text = payload.get("text") or payload.get("delta") or ""
        if text:
            out.append({"event": "message.delta", "delta": text})
    elif ev_type == "thinking.delta":
        text = payload.get("text") or payload.get("delta") or ""
        if text:
            out.append({"event": "reasoning.delta", "text": text})
    elif ev_type == "tool.start":
        out.append({
            "event": "tool.started",
            "tool": payload.get("name") or "tool",
            "preview": payload.get("args_text") or payload.get("context") or "",
            "tool_call_id": payload.get("tool_id") or payload.get("id"),
        })
    elif ev_type == "tool.complete":
        out.append({
            "event": "tool.completed",
            "tool": payload.get("name") or "tool",
            "preview": payload.get("result_text") or payload.get("summary") or "",
            "tool_call_id": payload.get("tool_id") or payload.get("id"),
            "duration": payload.get("duration_s"),
            "error": bool(payload.get("is_error") or payload.get("error")) or payload.get("success") is False,
        })
    elif ev_type == "approval.request":
        out.append({
            "event": "approval.request",
            "run_id": sid,
            "request_id": payload.get("prompt_id"),
            "prompt_id": payload.get("prompt_id"),
            "execution_generation": payload.get("execution_generation"),
            "choices": _choices(payload.get("choices")),
            "command": payload.get("command") or "",
            "description": payload.get("description") or "",
        })
    elif ev_type == "clarify.request":
        out.append({
            "event": "clarify.request",
            "run_id": sid,
            "request_id": payload.get("prompt_id"),
            "prompt_id": payload.get("prompt_id"),
            "execution_generation": payload.get("execution_generation"),
            "question": payload.get("question") or "",
            "choices": _clarify_choices(payload.get("choices")),
            "multi_select": bool(payload.get("multi_select")),
        })
    elif ev_type == "clarify.settled":
        out.append({"event": "clarify.settled", "prompt_id": payload.get("prompt_id")})
    elif ev_type == "approval.settled":
        out.append({"event": "approval.settled", "prompt_id": payload.get("prompt_id")})
    elif ev_type == "message.complete":
        text = payload.get("text")
        if not isinstance(text, str):
            text = payload.get("content") if isinstance(payload.get("content"), str) else ""
        outcome = payload.get("outcome") or payload.get("status") or "completed"
        if outcome in ("interrupted", "cancelled", "canceled", "stopped"):
            out.append({"event": "run.cancelled"})
        elif outcome in ("failed", "error"):
            err = payload.get("error") or "run failed"
            out.append({"event": "run.failed", "error": str(err)})
        else:
            out.append({
                "event": "run.completed",
                "output": text,
                "usage": _usage_from(payload.get("usage") if isinstance(payload.get("usage"), dict) else {}),
            })
        terminal = True
    return out, terminal


async def _emit_gateway_events(client, sid, terminal_seen):
    while True:
        try:
            frame = await client.events.get()
        except asyncio.CancelledError:
            return
        if isinstance(frame, Exception):
            emit({"event": "run.failed", "error": str(frame)})
            terminal_seen.set()
            return
        params = frame.get("params") if isinstance(frame.get("params"), dict) else None
        if not params:
            continue
        ev_type = params.get("type")
        payload = params.get("payload") if isinstance(params.get("payload"), dict) else {}
        ev_sid = params.get("session_id") or sid
        if ev_sid != sid and ev_type not in ("sessions.changed", "platforms.changed"):
            continue
        events, terminal = _translate_event(ev_type, payload, sid)
        for event in events:
            emit(event)
        seq = params.get("seq")
        if isinstance(seq, int):
            _emit_cursor(params.get("replay_epoch"), seq)
        if terminal:
            terminal_seen.set()
            return


async def _stdin_commands(client, sid, state):
    import threading
    loop = asyncio.get_running_loop()
    q: asyncio.Queue = asyncio.Queue()

    def _pump():
        # Daemon reader: a blocked readline must never keep the process alive after the run.
        try:
            for raw in sys.stdin:
                loop.call_soon_threadsafe(q.put_nowait, raw)
        except Exception:
            pass
        try:
            loop.call_soon_threadsafe(q.put_nowait, None)
        except Exception:
            pass

    threading.Thread(target=_pump, daemon=True).start()
    while True:
        line = await q.get()
        if line is None:
            return
        line = line.strip()
        if not line:
            continue
        try:
            cmd = json.loads(line)
        except Exception:
            continue
        kind = cmd.get("cmd")
        if kind == "approval":
            prompt_id = cmd.get("request_id") or cmd.get("prompt_id")
            generation = cmd.get("execution_generation")
            if prompt_id:
                try:
                    await client.rpc("approval.respond", session_id=sid,
                                     execution_generation=generation,
                                     prompt_id=prompt_id, choice=cmd.get("choice") or "deny")
                except Exception as exc:
                    emit({"event": "local.error", "text": "approval failed: %s" % exc})
        elif kind == "clarify":
            prompt_id = cmd.get("request_id") or cmd.get("prompt_id")
            generation = cmd.get("execution_generation")
            if prompt_id:
                try:
                    await client.rpc("clarify.respond", session_id=sid,
                                     execution_generation=generation,
                                     prompt_id=prompt_id, answer=cmd.get("answer") or "")
                except Exception as exc:
                    emit({"event": "local.error", "text": "clarify failed: %s" % exc})
        elif kind == "stop":
            try:
                snap = await client.rpc("session.resume", session_id=sid)
                gen = state.get("generation", snap.get("execution_generation"))
                await client.rpc("session.interrupt", session_id=sid, execution_generation=gen)
            except Exception as exc:
                emit({"event": "local.error", "text": "stop failed: %s" % exc})
        elif kind == "steer":
            # Join the running turn: session.redirect aborts only the in-flight model request and
            # appends the text as a user correction (degrades to steer while tools run). A rejected
            # answer means nothing is live to take it — the client keeps the message queued.
            text = (cmd.get("text") or "").strip()
            if text:
                try:
                    snap = await client.rpc("session.resume", session_id=sid, omit_messages=True)
                    gen = snap.get("execution_generation")
                    if type(gen) is not int:
                        gen = state.get("generation")
                    result = await client.rpc("session.redirect", session_id=sid, text=text,
                                              execution_generation=gen)
                    status = (result or {}).get("status") or "rejected"
                except Exception as exc:
                    emit({"event": "steer.result", "status": "error", "error": str(exc)})
                else:
                    emit({"event": "steer.result", "status": status})


async def _stream_gateway_events(client, sid, terminal_seen):
    """_emit_gateway_events that never lets the consumer die without ending the wait."""
    try:
        await _emit_gateway_events(client, sid, terminal_seen)
    except asyncio.CancelledError:
        raise
    except Exception as exc:  # malformed frame, parser bug: fail the turn instead of hanging
        emit({"event": "run.failed", "error": "event stream: %s" % exc})
        terminal_seen.set()


def _usage_from(raw, result=None):
    usage = raw if isinstance(raw, dict) else {}
    result = result if isinstance(result, dict) else {}
    input_tokens = next((usage.get(k) for k in ("prompt", "input", "input_tokens") if usage.get(k) is not None), 0)
    out_tokens = next((usage.get(k) for k in ("completion", "output", "output_tokens") if usage.get(k) is not None), 0)
    context_used = usage.get("context_used") or result.get("last_prompt_tokens") or 0
    context_max = usage.get("context_max") or result.get("context_length") or 0
    percent = usage.get("context_percent")
    if percent is None and context_max:
        percent = int(round(context_used * 100 / context_max))
    return {
        "input_tokens": int(input_tokens or 0),
        "output_tokens": int(out_tokens or 0),
        "total_tokens": int(usage.get("total") or usage.get("total_tokens") or 0),
        "context_used": int(context_used or 0),
        "context_max": int(context_max or 0),
        "context_percent": int(percent or 0),
    }


def _is_not_found(exc):
    text = str(exc).strip().lower()
    if text in ("not_found", "session_not_found", "session_missing") or "not_found" in text or "not found" in text:
        return True
    data = getattr(exc, "data", None)
    if isinstance(data, dict):
        reason = str(data.get("reason") or data.get("error") or "").lower()
        if reason in ("not_found", "session_not_found", "session_missing"):
            return True
        detail = str(data.get("detail") or "").lower()
        if "not found" in detail or "not_found" in detail:
            return True
    return getattr(exc, "code", None) in (4007, 4004, 404)


async def _resume_or_create(client, sid):
    """Resume *sid*; if the remote store no longer has it, create a fresh session and
    announce it so the client replaces the dead id instead of failing every send."""
    from hermes_cli.gateway_client import GatewayRPCError
    if not sid:
        created = await client.rpc("session.create", source="tui", request_id=uuid.uuid4().hex)
        new_sid = created.get("stored_session_id") or created.get("session_id")
        emit({"event": "session.created", "session_id": new_sid})
        return new_sid, None
    try:
        snap = await client.rpc("session.resume", session_id=sid)
        return sid, snap if isinstance(snap, dict) else {}
    except GatewayRPCError as exc:
        if not _is_not_found(exc):
            raise
        created = await client.rpc("session.create", source="tui", request_id=uuid.uuid4().hex)
        new_sid = created.get("stored_session_id") or created.get("session_id")
        emit({"event": "session.recreated", "session_id": new_sid, "missing": sid})
        return new_sid, None


async def _emit_terminal_receipt(client, sid, receipt):
    """A retried input_id hit an admission that already settled: replay its outcome instead
    of re-running the turn (no duplicate execution)."""
    admission_id = receipt.get("admission_id")
    detail = {}
    if admission_id:
        try:
            detail = await client.rpc("prompt.receipt", session_id=sid,
                                      admission_id=admission_id, include_result=True)
        except Exception:
            detail = {}
    result = detail.get("result") if isinstance(detail.get("result"), dict) else {}
    outcome = detail.get("outcome") or receipt.get("outcome")
    output = result.get("final_response")
    if output is None:
        output = result.get("output") or result.get("text") or ""
    if outcome in ("interrupted", "cancelled", "canceled", "stopped") or result.get("interrupted"):
        emit({"event": "run.cancelled"})
    elif outcome == "failed" or result.get("failed") or result.get("error"):
        emit({"event": "run.failed", "error": "turn already ended: %s" % (result.get("error") or outcome or "failed")})
    elif outcome == "completed" or output:
        emit({"event": "run.completed", "output": output, "usage": _usage_from(detail.get("usage"), result)})
    else:
        emit({"event": "run.failed", "error": "previous turn ended (%s)" % (outcome or "unknown")})


async def _drive_turn(client, sid, text, input_id=None, *, reattach=False,
                      replay_epoch=None, last_sequence=None, attach_only=False,
                      known_running=False):
    """Submit one turn on *sid* and stream its gateway events until it is terminal.

    With ``reattach`` the bridge first asks the gateway for frames after the saved cursor
    (``session.events.since``) and replays them: a retry after an ssh drop reattaches to the
    still-running or already-finished turn instead of re-submitting work. If the replay ring
    was evicted, the stable ``input_id`` still makes ``prompt.submit`` idempotent.
    """
    from hermes_cli.gateway_client import GatewayRPCError
    terminal = asyncio.Event()
    state = {}
    consumer = asyncio.create_task(_stream_gateway_events(client, sid, terminal))
    reader = asyncio.create_task(_stdin_commands(client, sid, state))
    waiter = None
    try:
        if reattach and replay_epoch and isinstance(last_sequence, int) and last_sequence >= 0:
            try:
                replay = await client.rpc("session.events.since", session_id=sid,
                                          replay_epoch=replay_epoch, last_sequence=last_sequence)
            except GatewayRPCError:
                replay = None
            if isinstance(replay, dict) and not replay.get("snapshot_required"):
                replay_terminal = False
                for frame in replay.get("events") or []:
                    if not isinstance(frame, dict):
                        continue
                    events, is_terminal = _translate_event(
                        frame.get("type"), frame.get("payload") if isinstance(frame.get("payload"), dict) else {}, sid)
                    for event in events:
                        emit(event)
                    seq = frame.get("seq")
                    if isinstance(seq, int):
                        _emit_cursor(frame.get("replay_epoch") or replay.get("replay_epoch"), seq)
                    if is_terminal:
                        replay_terminal = True
                if replay_terminal:
                    return
        if attach_only:
            # Attach to a turn HermesBar did not start (e.g. a watch notification woke the
            # session while no viewer was attached): never submit a prompt. If the gateway is
            # no longer running it, tell the client there is nothing to attach to.
            if not known_running:
                emit({"event": "attach.idle"})
                return
            receipt = {"status": "started"}
        else:
            # ``input_id`` is the admission identity: a retry passes the same id and the gateway
            # replays the existing admission instead of running the turn a second time.
            try:
                submit_params = {"session_id": sid, "input_id": input_id or uuid.uuid4().hex, "text": text}
                turn_hint = (os.environ.get("HERMESBAR_TURN_HINT") or "").strip()
                if turn_hint:
                    # api_text is what the model sees this turn; the persisted user message stays
                    # the clean text (keeps history sync free of prompt scaffolding).
                    submit_params["api_text"] = text + "\n\n" + turn_hint
                receipt = await client.rpc("prompt.submit", **submit_params)
            except GatewayRPCError as exc:
                text_err = str(exc).lower()
                if reattach and ("busy" in text_err or "conflict" in text_err or "inflight" in text_err or "in_flight" in text_err):
                    # The original admission is still running on the remote: just stay attached.
                    receipt = {"status": "started"}
                else:
                    raise
        if isinstance(receipt, dict) and receipt.get("status") == "terminal":
            await _emit_terminal_receipt(client, sid, receipt)
            return
        waiter = asyncio.create_task(terminal.wait())
        done, _pending = await asyncio.wait({waiter, consumer}, return_when=asyncio.FIRST_COMPLETED)
        if waiter not in done and not terminal.is_set():
            emit({"event": "run.failed",
                  "error": "gateway event stream ended before the run finished"})
    except GatewayRPCError as exc:
        emit({"event": "run.failed", "error": "%s%s" % (exc, exc.data or "")})
    except Exception as exc:
        emit({"event": "run.failed", "error": str(exc)})
    finally:
        tasks = [task for task in (consumer, reader, waiter) if task is not None]
        for task in tasks:
            task.cancel()
        for task in tasks:
            try:
                await task
            except BaseException:
                pass


async def run_turn(args):
    from hermes_cli.gateway_client import connect_gateway, GatewayRPCError
    if getattr(args, "prompt_stdin", False):
        # One JSON line on stdin (written by HermesBar right after spawn): keeps long prompts
        # off argv (ARG_MAX / ps exposure). The rest of stdin stays the command channel.
        import base64
        raw = sys.stdin.readline()
        try:
            payload = json.loads(raw) if raw else {}
            text = base64.b64decode(payload.get("prompt_b64") or "").decode("utf-8")
        except Exception as exc:
            emit({"event": "run.failed", "error": "bad prompt on stdin: %s" % exc})
            return
    elif getattr(args, "prompt_b64", ""):
        import base64
        text = base64.b64decode(args.prompt_b64).decode("utf-8")
    else:
        with open(args.input_file, "r", encoding="utf-8") as fh:
            text = fh.read()
    async with connect_gateway() as client:
        try:
            sid, snap = await _resume_or_create(client, args.session_id or "")
        except GatewayRPCError as exc:
            emit({"event": "run.failed", "error": "%s%s" % (exc, exc.data or "")})
            return
        if isinstance(snap, dict):
            _emit_cursor(snap.get("replay_epoch"), snap.get("last_sequence"))
        await _drive_turn(
            client, sid, text, (getattr(args, "input_id", "") or "").strip(),
            reattach=bool(getattr(args, "reattach", False)),
            replay_epoch=(getattr(args, "replay_epoch", "") or "") or None,
            last_sequence=getattr(args, "last_sequence", -1),
            attach_only=bool(getattr(args, "attach_only", False)),
            known_running=bool(snap.get("running")) if isinstance(snap, dict) else False,
        )


def _parse_compress_args(rest):
    tokens = rest.split()
    preview = False
    partial = False
    keep_last = 2
    focus = []
    i = 0
    while i < len(tokens):
        tok = tokens[i]
        if tok == "--preview":
            preview = True
            i += 1
        elif tok == "here":
            partial = True
            i += 1
            if i < len(tokens) and tokens[i].isdigit():
                keep_last = max(0, int(tokens[i]))
                i += 1
        elif tok == "--aggressive":
            focus.append(tok)
            i += 1
        else:
            focus.append(tok)
            i += 1
    payload = {}
    if preview:
        payload["preview"] = True
    if partial:
        payload["partial"] = True
        payload["keep_last"] = keep_last
    if focus:
        payload["focus"] = " ".join(focus)
    return payload


async def run_slash(args):
    from hermes_cli.gateway_client import connect_gateway, GatewayRPCError
    raw = args.command.strip()
    if raw.startswith("/"):
        raw = raw[1:]
    name, _, rest = raw.partition(" ")
    name = name.strip().lower()
    rest = rest.strip()
    async with connect_gateway() as client:
        sid = args.session_id or ""
        try:
            if not sid:
                created = await client.rpc("session.create", source="tui",
                                           request_id=uuid.uuid4().hex)
                sid = created.get("stored_session_id") or created.get("session_id")
                emit({"event": "session.created", "session_id": sid})
            else:
                await client.rpc("session.resume", session_id=sid)
        except GatewayRPCError as exc:
            emit({"event": "local.output", "text": "Error: %s%s" % (exc, exc.data or "")})
            return
        try:
            if name in ("compress", "compact"):
                payload = _parse_compress_args(rest)
                if payload.get("focus") == "--aggressive":
                    emit({"event": "local.output", "text": "--aggressive is not supported."})
                    return
                snap = await client.rpc("session.resume", session_id=sid)
                result = await client.rpc(
                    "session.mutate", session_id=sid, operation="compress", payload=payload,
                    request_id=uuid.uuid4().hex, expected_revision=snap["revision"],
                    expected_generation=snap["execution_generation"], _timeout=660)
                if result.get("status") == "preview":
                    text = "\n".join(str(x) for x in result.get("lines") or [])
                else:
                    text = _summary_lines(result)
                new_sid = result.get("stored_session_id") or result.get("session_id")
                if isinstance(new_sid, str) and new_sid and new_sid != sid:
                    emit({"event": "session.created", "session_id": new_sid})
                emit({"event": "local.output", "text": text or "Compressed."})
                # Compression rewrites the session context: push the new size so the header
                # Ctx/Tok/cost update immediately instead of staying on the pre-compress value.
                try:
                    cb = await client.rpc("session.context_breakdown",
                                          session_id=new_sid or sid)
                    est = cb.get("estimated_total") if isinstance(cb, dict) else None
                    if isinstance(est, (int, float)) and est > 0:
                        emit({"event": "context.tokens",
                              "session_id": new_sid or sid, "tokens": int(est),
                              "context_max": int(cb.get("context_max") or 0)})
                except Exception:
                    pass
            elif name in ("title", "rename"):
                if not rest:
                    reply = await client.rpc("slash.exec", session_id=sid, command="title")
                    emit({"event": "local.output", "text": reply.get("output") or "No title."})
                else:
                    snap = await client.rpc("session.resume", session_id=sid)
                    result = await client.rpc(
                        "session.mutate", session_id=sid, operation="rename",
                        payload={"title": rest}, request_id=uuid.uuid4().hex,
                        expected_revision=snap["revision"])
                    title = result.get("title") or rest
                    emit({"event": "title", "title": title})
                    emit({"event": "local.output", "text": "Session title set: %s" % title})
            elif name == "yolo":
                word = rest.lower()
                kwargs = {"session_id": sid, "key": "yolo"}
                if word in ("on", "off"):
                    kwargs["value"] = "1" if word == "on" else "0"
                elif word not in ("", "status"):
                    emit({"event": "local.output", "text": "Usage: /yolo [on|off]"})
                    return
                result = await client.rpc("config.set", **kwargs)
                emit({"event": "local.output",
                      "text": "YOLO %s for this session" % ("on" if str(result.get("value")) == "1" else "off")})
            elif name == "stop":
                snap = await client.rpc("session.resume", session_id=sid)
                await client.rpc("session.interrupt", session_id=sid,
                                 execution_generation=snap.get("execution_generation"))
                emit({"event": "local.output", "text": "Interrupted."})
            else:
                command = name + ((" " + rest) if rest else "")
                reply = await client.rpc("slash.exec", session_id=sid, command=command)
                if (isinstance(reply, dict) and reply.get("type") in ("send", "skill")
                        and isinstance(reply.get("message"), str) and reply["message"].strip()):
                    # Prompt/skill commands (/learn, /plan, /init, /moa, /blueprint, skill
                    # slash commands): the gateway hands back the rewritten prompt for the
                    # client to submit as this conversation's next turn. Drive that turn here
                    # so the tab streams it like any other reply.
                    if reply.get("notice"):
                        emit({"event": "local.output", "text": str(reply["notice"])})
                    await _drive_turn(client, sid, reply["message"])
                    return
                if isinstance(reply, dict):
                    text = reply.get("output") or reply.get("notice") or reply.get("message")
                    if not text:
                        text = reply.get("display") or ("/%s: use the composer to submit." % name)
                    if not text:
                        text = json.dumps(reply, ensure_ascii=False)
                else:
                    text = str(reply)
                emit({"event": "local.output", "text": str(text)})
        except GatewayRPCError as exc:
            detail = ""
            data = getattr(exc, "data", None)
            if isinstance(data, dict) and data.get("detail"):
                detail = ": " + str(data["detail"])
            emit({"event": "local.output", "text": "Error: %s%s%s" % (exc, detail, (" " + str(data)) if data and not detail else "")})
        except Exception as exc:
            emit({"event": "local.output", "text": "Error: %s" % exc})


async def run_probe(args):
    """Cheap connectivity probe: reach the gateway, resume the session read-only and report
    running state, replay cursor and any pending prompts."""
    from hermes_cli.gateway_client import connect_gateway, GatewayRPCError
    sid = args.session_id or ""
    result = {"event": "probe.result", "ok": True, "session_id": sid, "found": True, "running": False}
    try:
        async with connect_gateway() as client:
            if not sid:
                await client.rpc("ping")
                emit(result)
                return
            try:
                snap = await client.rpc("session.resume", session_id=sid, omit_messages=True)
            except GatewayRPCError as exc:
                if _is_not_found(exc):
                    result["found"] = False
                else:
                    raise
            else:
                result["running"] = bool(snap.get("running"))
                result["replay_epoch"] = snap.get("replay_epoch")
                result["last_sequence"] = snap.get("last_sequence")
                result["pending_prompts"] = len(snap.get("prompts") or [])
                result["open_requests"] = len(snap.get("open_requests") or [])
                result["message_count"] = snap.get("message_count") or 0
    except Exception as exc:
        result["ok"] = False
        result["error"] = str(exc)
    emit(result)


async def run_delete(args):
    from hermes_cli.gateway_client import connect_gateway, GatewayRPCError
    sid = args.session_id
    if not sid:
        emit({"event": "local.output", "text": "No session to delete."})
        return
    async with connect_gateway() as client:
        try:
            snap = await client.rpc("session.resume", session_id=sid)
            result = await client.rpc(
                "session.mutate", session_id=sid, operation="delete", payload={},
                request_id=uuid.uuid4().hex, expected_revision=snap["revision"],
                expected_generation=snap["execution_generation"], _timeout=60)
            emit({"event": "session.deleted", "session_id": sid, "result": result})
        except GatewayRPCError as exc:
            emit({"event": "local.error", "text": "delete failed: %s %s" % (exc, exc.data or "")})
        except Exception as exc:
            emit({"event": "local.error", "text": "delete failed: %s" % exc})


async def run_end(args):
    """End the session on the gateway (Ctrl+E on a remote tab): resume to get a viewer
    subscription, then ``session.detach {end_reason}`` — the viewer close the TUI's /new does.
    Stamps ``sessions.end_reason`` like the local PATCH /api/sessions/<sid> does."""
    from hermes_cli.gateway_client import connect_gateway, GatewayRPCError
    sid = args.session_id or ""
    reason = args.end_reason or "closed"
    result = {"event": "end.result", "ok": False, "session_id": sid, "end_reason": reason}
    if not sid:
        result["error"] = "no session id"
        emit(result)
        return
    try:
        async with connect_gateway() as client:
            try:
                snap = await client.rpc("session.resume", session_id=sid, omit_messages=True)
            except GatewayRPCError as exc:
                if _is_not_found(exc):
                    result["ok"] = True
                    result["found"] = False
                    emit(result)
                    return
                raise
            sub = snap.get("subscription_id") or ""
            if not sub:
                raise RuntimeError("session.resume returned no subscription_id")
            det = await client.rpc("session.detach", session_id=sid, subscription_id=sub,
                                   end_reason=reason)
            result["ok"] = True
            result["found"] = True
            result["detached"] = bool(det.get("detached"))
    except Exception as exc:
        result["error"] = str(exc)
    emit(result)


async def run_context(args):
    from hermes_cli.gateway_client import connect_gateway, GatewayRPCError
    sid = args.session_id or ""
    if not sid:
        emit({"event": "context.error", "error": "No session yet."})
        return
    async with connect_gateway() as client:
        try:
            payload = await client.rpc("session.context_breakdown", session_id=sid)
            emit({"event": "context.breakdown", "payload": payload})
        except GatewayRPCError as exc:
            emit({"event": "context.error", "error": "%s%s" % (exc, exc.data or "")})
        except Exception as exc:
            emit({"event": "context.error", "error": str(exc)})


def _hermesbar_state_path():
    override = os.environ.get("HERMESBAR_STATE_PATH")
    if override:
        return override
    return os.path.join(os.path.expanduser("~"), "Library", "Application Support",
                        "HermesBar", "state.json")


def _tab_titles_path():
    return os.path.join(os.path.expanduser("~"), ".hermes", "hermesbar", "tab_titles.json")


def _load_tab_titles():
    try:
        with open(_tab_titles_path(), "r", encoding="utf-8") as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) else {}
    except (FileNotFoundError, ValueError):
        return {}


def run_tabs(args):
    """Same-title continuation lookup: the HermesBar running on THIS host keeps a tab's
    `customTitle` → `sessionID` map in its state.json (open tabs, wins), and tabs closed
    with "Close Tab Only" are remembered in ~/.hermes/hermesbar/tab_titles.json (index).
    Remote tabs are skipped (that session lives on another host, not this one)."""
    result = {"event": "tabs.list", "ok": True, "tabs": []}
    path = _hermesbar_state_path()
    live = set()
    try:
        with open(path, "r", encoding="utf-8") as fh:
            state = json.load(fh)
    except FileNotFoundError:
        result["note"] = "no HermesBar state on this host"
    except Exception as exc:
        result["ok"] = False
        result["error"] = str(exc)
    else:
        for item in (state.get("sessions") or []):
            if item.get("remoteHost"):
                continue
            sid = item.get("sessionID") or ""
            title = (item.get("customTitle") or "").strip()
            if not sid or not title:
                continue
            live.add(title)
            result["tabs"].append({"title": title, "session_id": sid,
                                   "messages": len(item.get("conversation") or [])})
    for title, entry in _load_tab_titles().items():
        sid = (entry or {}).get("session_id") or ""
        if not sid or not title or title in live:
            continue
        result["tabs"].append({"title": title, "session_id": sid, "messages": 0, "closed": True})
    emit(result)


def run_remember(args):
    """Remember title → session id for a tab closed with "Close Tab Only": the session is
    left alive on the gateway and a later tab renamed to the same title continues it."""
    sid = args.session_id or ""
    title = (args.title or args.command or "").strip()
    result = {"event": "remember.result", "ok": False, "session_id": sid, "title": title}
    if not sid or not title:
        result["error"] = "session id and title required"
        emit(result)
        return
    path = _tab_titles_path()
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        data = _load_tab_titles()
        data[title] = {"session_id": sid, "saved_at": time.time()}
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(data, fh, ensure_ascii=False, indent=1)
        os.replace(tmp, path)
        result["ok"] = True
    except Exception as exc:
        result["error"] = str(exc)
    emit(result)


async def run_history(args):
    """Emit one stored session's chat transcript so another HermesBar can rebuild the tab:
    user/assistant rows only — tool rows, archived duplicates and the /compress
    "[PRIOR CONTEXT …]" summary block are dropped."""
    sid = args.session_id or ""
    if not sid:
        emit({"event": "history.error", "error": "no session id"})
        return
    from hermes_cli.gateway_client import connect_gateway, GatewayRPCError
    try:
        async with connect_gateway() as client:
            try:
                snap = await client.rpc("session.resume", session_id=sid)
            except GatewayRPCError as exc:
                if _is_not_found(exc):
                    emit({"event": "history.error", "error": "session not found", "not_found": True})
                    return
                raise
            emit({"event": "history.begin", "session_id": sid,
                  "replay_epoch": snap.get("replay_epoch") or "",
                  "last_sequence": snap.get("last_sequence"),
                  "running": bool(snap.get("running")),
                  "message_count": int(snap.get("message_count") or 0)})
            rows = []
            for m in (snap.get("messages") or []):
                if m.get("archived"):
                    continue
                role = m.get("role") or ""
                if role not in ("user", "assistant"):
                    continue
                content = m.get("content")
                if isinstance(content, list):
                    content = "".join(p.get("text", "") for p in content if isinstance(p, dict))
                if not isinstance(content, str) or not content.strip():
                    continue
                head = content.lstrip()
                if head.startswith(("[PRIOR CONTEXT", "[CONTEXT COMPACTION")):
                    continue  # /compress or auto-compaction summary block, not a chat bubble
                if role == "user" and head.startswith("[System:"):
                    continue  # gateway notice marker row
                ts = m.get("timestamp")
                rows.append({"role": role, "text": content,
                             "timestamp": float(ts) if isinstance(ts, (int, float)) else 0.0})
            for i in range(0, len(rows), 25):
                emit({"event": "history.messages", "session_id": sid, "messages": rows[i:i + 25]})
            emit({"event": "history.done", "session_id": sid, "count": len(rows)})
    except Exception as exc:
        emit({"event": "history.error", "error": str(exc)})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["run", "slash", "delete", "context", "probe", "end", "tabs", "history", "remember"])
    parser.add_argument("--session-id", default="")
    parser.add_argument("--input-file", default="")
    parser.add_argument("--command", default="")
    parser.add_argument("--prompt-b64", default="")
    parser.add_argument("--input-id", default="")
    parser.add_argument("--prompt-stdin", action="store_true")
    parser.add_argument("--reattach", action="store_true")
    parser.add_argument("--attach-only", action="store_true")
    parser.add_argument("--replay-epoch", default="")
    parser.add_argument("--last-sequence", type=int, default=-1)
    parser.add_argument("--end-reason", default="closed")
    parser.add_argument("--title", default="")
    args = parser.parse_args()
    if args.mode == "run":
        asyncio.run(run_turn(args))
    elif args.mode == "slash":
        asyncio.run(run_slash(args))
    elif args.mode == "context":
        asyncio.run(run_context(args))
    elif args.mode == "probe":
        asyncio.run(run_probe(args))
    elif args.mode == "end":
        asyncio.run(run_end(args))
    elif args.mode == "tabs":
        run_tabs(args)
    elif args.mode == "history":
        asyncio.run(run_history(args))
    elif args.mode == "remember":
        run_remember(args)
    else:
        asyncio.run(run_delete(args))


if __name__ == "__main__":
    main()
