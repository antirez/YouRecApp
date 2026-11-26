#!/usr/bin/env python3
"""Drive a real HTTPS editing session from macOS. Run after build-for-testing."""
import argparse
import array
import json
import math
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import time
import uuid

parser = argparse.ArgumentParser(description=__doc__)
dest = parser.add_mutually_exclusive_group(required=True)
dest.add_argument("--simulator")
dest.add_argument("--device", help="Physical iPhone Xcode destination ID")
parser.add_argument("--xctestrun", type=Path, required=True)
parser.add_argument("--output", type=Path, required=True)
parser.add_argument("--speech", action="store_true", help="Transcribe a spoken fixture staged in Documents/SubtitlesQA/input.mov using the installed speech model")
parser.add_argument("--speech-source", type=Path, help="Compare the exported sound with this local copy of the spoken fixture")
args = parser.parse_args()
args.output.mkdir(parents=True, exist_ok=True)
out = args.output.resolve()


def check(condition, message):
    if not condition:
        raise RuntimeError(message)

def audio_offset(source, export, cut):
    rate = 8000
    def samples(path):
        raw = subprocess.check_output(["ffmpeg", "-v", "error", "-i", str(path), "-vn", "-ar", str(rate),
                                       "-ac", "1", "-f", "f32le", "-"])
        return array.array("f", raw)
    ref, actual = samples(source), samples(export)
    offset = round(cut * rate)
    # Ignore AAC priming at the very start, and use the most energetic 100ms
    # window of speech so a pause cannot give a false alignment.
    starts = range(rate // 10, min(len(actual) - 800, rate), 200)
    start = max(starts, key=lambda i: sum(x*x for x in actual[i:i+800]))
    window = actual[start:start+800]
    energy = sum(x*x for x in window)
    def correlation(delta):
        refwin = ref[offset+start+delta:offset+start+delta+len(window)]
        return sum(x*y for x,y in zip(window, refwin)) / max(1e-12, math.sqrt(energy * sum(y*y for y in refwin)))
    score, shift = max((correlation(i), i) for i in range(-600, 601))
    check(score > 0.85, f"Exported speech does not match the source (correlation {score:.3f})")
    return shift / rate

def wait(fn, timeout=50):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = fn()
        if value:
            return value
        if runner.poll() is not None:
            raise RuntimeError("UI test stopped; see " + str(out / "ui.log"))
        time.sleep(0.4)
    raise RuntimeError("Timed out: " + fn.__name__)


with tempfile.TemporaryDirectory(prefix="yourec-client-") as tmp:
    jar = Path(tmp) / "session"
    base = plistlib.loads(args.xctestrun.read_bytes())
    target = base["YouRecUITests"]
    target.setdefault("EnvironmentVariables", {})["YOUREC_AGENT_CLIENT_QA"] = "1"
    if args.speech:
        target["EnvironmentVariables"]["YOUREC_AGENT_SPEECH_QA"] = "1"
    # Xcode interprets __TESTROOT__ relative to the .xctestrun.
    runfile = args.xctestrun.with_name("RemoteEditor-" + str(uuid.uuid4()) + ".xctestrun")
    runfile.write_bytes(plistlib.dumps(base))
    destination = "platform=iOS Simulator,id=" + args.simulator if args.simulator else "platform=iOS,id=" + args.device
    with open(out / "ui.log", "w") as log:
        runner = subprocess.Popen(["xcodebuild", "test-without-building", "-xctestrun", str(runfile),
                                   "-destination", destination,
                                   "-parallel-testing-enabled", "NO",
                                   "-only-testing:YouRecUITests/EditorUITests/testRemoteEditorFromComputer"], stdout=log, stderr=log)
        try:
            def instructions():
                value = (out / "ui.log").read_text(errors="replace")
                return re.search(r"Remote client endpoint (https://[0-9.]+:\d+)/get-api-doc (sha256//[A-Za-z0-9+/=]+)", value)

            match = wait(instructions, 150)
            base_url, pin = match.groups()

            def http(path, body=None, auth=True, expected=200):
                command = ["curl", "--silent", "--show-error", "--http1.1", "--insecure", "--pinnedpubkey", pin,
                           "--max-time", "150", "--write-out", "\n%{http_code}"]
                if auth:
                    command += ["-b", str(jar), "-c", str(jar)]
                if body is not None:
                    command += ["-H", "Content-Type: application/json", "--data-binary", "@-"]
                r = subprocess.run(command + [base_url + path], input=json.dumps(body).encode() if body is not None else None, capture_output=True)
                check(r.returncode == 0, r.stderr.decode())
                raw, code = r.stdout.rsplit(b"\n", 1)
                check(int(code) == expected, f"{path} returned {code!r}: {raw[:500]!r}")
                return raw

            def get(path):
                return json.loads(http(path))

            def post(path, revision, expected=200, **params):
                body = dict(revision=revision, requestID=str(uuid.uuid4()), **params)
                return body, json.loads(http(path, body, expected=expected))

            def finish_job(job):
                def finished():
                    result = get("/job?id=" + job["job"])
                    check(result["state"] not in {"failed", "cancelled", "paused"}, str(result))
                    return result if result["state"] == "complete" else None
                return wait(finished, 165)

            http("/timeline", auth=False, expected=403)
            http("/get-api-doc", expected=403)
            doc = get("/get-api-doc")
            print("Connected to", doc["project"], flush=True)
            orig = get("/timeline")
            check([p["id"] for p in get("/projects")["projects"]] == [orig["projectID"]], "Session exposed an unrelated project")
            check(orig["video"] and orig["audio"] and orig["duration"] >= 6, "Missing fixture tracks")
            if args.speech:
                check(not get("/transcript")["phrases"], "Fixture already has subtitles")
                _, job = post("/transcribe", orig["revision"], expected=202, range=dict(start=0,end=13), language="English")
                finish_job(job)
            captions = get("/transcript")["phrases"]
            check(captions and captions[0]["words"], "Missing timed words")
            if args.speech:
                speech = " ".join(cue["text"] for cue in captions).lower()
                check("camera" in speech and "blue" in speech, "Unexpected transcription: " + speech)
                check(orig["revision"] == get("/timeline")["revision"], "Transcription changed the project")
                (out / "transcription.json").write_text(json.dumps(captions, indent=2))
            sheet = get("/sheet?mode=hybrid&size=8")
            grid = http(sheet["image"])
            check(any(tile.get("cueID") for tile in sheet["tiles"]), "Contact sheet missing its speech cues")
            check(len(sheet["tiles"]) == 64 and grid[:2] == b"\xff\xd8", "Incomplete 8x8 contact sheet")
            (out / "overview.jpg").write_bytes(grid)
            tile = sheet["tiles"][26]
            (out / "detail.jpg").write_bytes(http("/frame?time=" + str(tile["time"])))
            if args.speech:
                changes = get("/sheet?mode=shots&size=8")
                check(3 <= len(changes["tiles"]) < 64, "Distinct shots lost or static frames repeated")
                (out / "shots.jpg").write_bytes(http(changes["image"]))
                still = get("/sheet?mode=shots&start=14&end=17&size=4")
                check(len(still["tiles"]) == 1, "Static blue shot generated redundant tiles")
            for mode in ["even", "shots"]:
                follow = get(f"/sheet?size=2&mode={mode}&start={tile['start']}&end={tile['end']}")
                check(0 < len(follow["tiles"]) <= 4, "Unexpected detail tile count")
            src = orig["video"][0]["source"]
            check(http("/frame?source=" + src + "&time=1")[:2] == b"\xff\xd8", "Missing source frame")
            duplicate_request, copy = post("/duplicate", orig["revision"], name="Remote QA short")
            check(copy["projectID"] != orig["projectID"], "Duplicate did not open")
            check(json.loads(http("/duplicate", duplicate_request)) == copy, "Duplicate retry created another project")
            rev = copy["revision"]
            ops = [dict(op="assemble", ranges=[dict(start=4, end=5), dict(start=1, end=3)]),
                   dict(op="reframe", shape="portrait"), dict(op="grade", look="mono", rise=0.4)]
            if args.speech:
                _, selects = post("/draft", rev, name="From the transcript", operations=[
                    dict(op="captions", wordsPerCaption=4), dict(op="assemble", cueIDs=[captions[0]["id"]])])
                check(abs(selects["duration"] - (captions[0]["end"] - captions[0]["start"])) < 0.001, "Cue did not map to its reported time")
            post("/draft", rev, expected=422, name="Invalid range", operations=[dict(op="assemble", ranges=[dict(start=4,end=2)])])
            _, draft = post("/draft", rev, name="Interview short", operations=ops)
            check(get("/timeline")["revision"] == rev and abs(draft["duration"] - 3) < 0.001, "Draft changed the open timeline")
            d = draft["draft"]
            joins = get("/sheet?size=4&mode=joins&draft=" + d)
            (out / "joins.jpg").write_bytes(http(joins["image"]))
            movie = http("/audition?start=0.5&end=1.5&draft=" + d)
            (out / "join.mp4").write_bytes(movie)
            tracks = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-show_entries",
                "stream=codec_type,width,height:format=duration", "-of", "json", str(out / "join.mp4")]))
            check({s["codec_type"] for s in tracks["streams"]} == {"video", "audio"}, "Audition lost picture or sound")
            check(abs(float(tracks["format"]["duration"]) - 1) < 0.1, "Audition has wrong duration")
            if args.speech:
                levels = subprocess.run(["ffmpeg", "-nostdin", "-i", str(out / "join.mp4"), "-vn", "-af",
                    "volumedetect", "-f", "null", "-"], capture_output=True, text=True, check=True)
                peak = re.search(r"max_volume: ([-.0-9]+) dB", levels.stderr)
                check(peak and float(peak[1]) > -55, "Join audition has no audible speech")
            before = http("/frame?time=1.5&draft=" + d)
            cmd, committed = post("/commit", rev, draft=d)
            check(json.loads(http("/commit", cmd)) == committed, "Commit was not idempotent")
            post("/edits", rev, expected=409, name="Stale request", operations=[dict(op="split",time=1)])
            final = get("/timeline")
            check(abs(final["duration"] - 3) < 0.002 and final["canvas"][1] > final["canvas"][0], "Short has incorrect shape or duration")
            def updated_frame():
                try:
                    return http("/frame?time=1.5")
                except RuntimeError as err:
                    if "409" in str(err):
                        return None
                    raise
            after = wait(updated_frame)
            (out / "committed.jpg").write_bytes(after)
            check(before == after, "Draft and committed frame differ")
            _, export = post("/export", final["revision"], expected=202)
            finish_job(export)
            post("/seek", final["revision"], time=0.6)
            def undone():
                p = get("/timeline")
                return p if p["duration"] == orig["duration"] else None
            restored = wait(undone)
            post("/seek", restored["revision"], time=3.153)
            wait(lambda: get("/timeline")["playing"])
            def stopped():
                state = get("/timeline")
                return state if not state["playing"] and state["playhead"] > 3.7 else None
            stop = wait(stopped)["playhead"]
            _, pause_receipt = post("/pause", restored["revision"])
            check(pause_receipt["time"] == stop and not pause_receipt["playing"], "Reading the stopped clock moved the edit point")
            def split_at_stop():
                state = get("/timeline")
                return state if state["revision"] != restored["revision"] else None
            split = wait(split_at_stop)
            tick = 1 / 240000
            for track in ("video", "audio"):
                check(any(abs(item["start"] - stop) <= tick for item in split[track]), f"{track} cut drifted from {stop:.8f}")
            _, kept = post("/edits", split["revision"], name="First words after Stop", operations=[
                dict(op="assemble", ranges=[dict(start=stop, end=stop+1.25)])])
            _, spoken_export = post("/export", kept["revision"], expected=202)
            finish_job(spoken_export)
            check({p["id"] for p in get("/projects")["projects"]} == {orig["projectID"], copy["projectID"]}, "Incorrect authorized projects")
            post("/open", kept["revision"], projectID=str(uuid.uuid4()), expected=403)
            _, original_again = post("/open", kept["revision"], projectID=orig["projectID"])
            check(original_again["revision"] == orig["revision"], "Source was modified while editing its copy")
            def seek_original():
                try:
                    post("/seek", original_again["revision"], time=1.2)
                    return True
                except RuntimeError as err:
                    if "409" in str(err):
                        return None
                    raise
            wait(seek_original)
            check(runner.wait(timeout=90) == 0, "Phone-side Undo or disconnect failed")
            print(f"Physical controls and API agreed on the cut at {stop:.8f}s (within one edit tick).")
            if args.speech_source and args.device:
                library = uuid.UUID(re.search(r"Remote QA library ([-A-F0-9]{36})", (out / "ui.log").read_text())[1])
                folder = f"Documents/RecoveryUITestSessions/{str(library).upper()}/EditorUITestProjects/{copy['projectID']}/Exports"
                device = ["--device", args.device, "--domain-type", "appDataContainer", "--domain-identifier", "com.antirez.yourec"]
                listing = Path(tmp) / "listing.json"
                subprocess.run(["xcrun","devicectl","device","info","files",*device,"--subdirectory",folder,
                                "--json-output",str(listing),"--quiet"], check=True)
                movies = [f for f in json.loads(listing.read_bytes())["result"]["files"] if re.fullmatch(r"[-A-Fa-f0-9]{36}\.mp4", f["relativePath"])]
                name = max(movies, key=lambda f: f["metadata"]["lastModDate"])["relativePath"]
                movie = out / "after-stop.mp4"
                subprocess.run(["xcrun","devicectl","device","copy","from",*device,"--source",folder+"/"+name,
                                "--destination",str(movie),"--quiet"], check=True)
                drift = audio_offset(args.speech_source, movie, stop)
                check(abs(drift) <= 0.01, f"Exported speech drifted {drift*1000:.2f}ms")
                print(f"Measured exported speech offset: {drift*1000:.3f}ms")
            print("Passed approval, 8x8 inspection, timed words, project duplication, selects, framing, grading, join audition, draft parity, Undo and disconnect.")
        finally:
            if runner.poll() is None:
                runner.terminate()
                runner.wait(timeout=15)
            runfile.unlink(missing_ok=True)
