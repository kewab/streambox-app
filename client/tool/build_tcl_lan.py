#!/usr/bin/env python3
"""Build a TCL Lingkong release APK with persistent signing and LAN OTA manifest."""

import argparse
import hashlib
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
import urllib.request
import zipfile
from datetime import datetime, timezone
from pathlib import Path

from generate_update_manifest import parse_badging, parse_certificate

TOOL_DIR = Path(__file__).resolve().parent
CLIENT = TOOL_DIR.parent
REPO = CLIENT.parent
DIST = REPO / "dist"
STATE_DIR = Path.home() / ".streambox-tcl"
SIGNING_ENV = STATE_DIR / "signing.env"
VERSION_STATE = STATE_DIR / "version-code.json"
MAX_APK_BYTES = 220 * 1000 * 1000


def log(message):
    print(message, flush=True)


def fail(message):
    raise SystemExit(f"ERROR: {message}")


def lan_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("192.0.2.1", 80))
        return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"
    finally:
        s.close()


def read_signing_env():
    if not SIGNING_ENV.is_file():
        fail(f"缺少签名环境文件 {SIGNING_ENV}（不要提交到仓库）")
    values = {}
    for raw in SIGNING_ENV.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if line.startswith("export "):
            line = line[len("export "):]
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        values[key.strip()] = value.strip().strip('"').strip("'")
    for key in (
        "ANDROID_KEYSTORE_PATH",
        "ANDROID_KEYSTORE_PASSWORD",
        "ANDROID_KEY_ALIAS",
        "ANDROID_KEY_PASSWORD",
    ):
        if not values.get(key):
            fail(f"{SIGNING_ENV} 缺少 {key}")
    if not Path(values["ANDROID_KEYSTORE_PATH"]).expanduser().is_file():
        fail(f"签名文件不存在：{values['ANDROID_KEYSTORE_PATH']}")
    return values


def find_build_tools(sdk):
    dirs = []
    for entry in (sdk / "build-tools").iterdir():
        if not entry.is_dir():
            continue
        try:
            key = tuple(int(x) for x in entry.name.split("."))
        except ValueError:
            continue
        if all((entry / tool).is_file() for tool in ("aapt", "apksigner", "zipalign")):
            dirs.append((key, entry))
    if not dirs:
        fail(f"找不到完整 build-tools：{sdk / 'build-tools'}")
    return sorted(dirs, key=lambda item: item[0])[-1][1]


def resolve_toolchain(args):
    java_home = Path(args.java_home or os.environ.get("STREAMBOX_TCL_JAVA_HOME") or
                     (Path.home() / "development/jdk21/Contents/Home"))
    if not (java_home / "bin/java").is_file():
        java_home = Path(os.environ["JAVA_HOME"]) if os.environ.get("JAVA_HOME") else None
    if java_home is None or not (java_home / "bin/java").is_file():
        fail("未找到 JDK 21（默认 ~/development/jdk21/Contents/Home，可用 --java-home 指定）")

    flutter_root = Path(args.flutter_root or os.environ.get("FLUTTER_ROOT") or
                        (Path.home() / "development/flutter"))
    if not (flutter_root / "bin/flutter").is_file():
        which = shutil.which("flutter")
        if not which:
            fail("未找到 Flutter SDK（可用 --flutter-root 指定）")
        flutter_root = Path(which).resolve().parent.parent

    sdk = Path(args.sdk or os.environ.get("ANDROID_HOME") or "/tmp/guga-android-sdk")
    if not (sdk / "platform-tools").is_dir():
        fail(f"未找到 Android SDK：{sdk}（可用 --sdk 指定）")
    return java_home, flutter_root, sdk, find_build_tools(sdk)


def next_version(version_name_override=None):
    pubspec = (CLIENT / "pubspec.yaml").read_text(encoding="utf-8")
    match = re.search(r"^version:\s*([\d.]+)\+(\d+)\s*$", pubspec, re.MULTILINE)
    if not match:
        fail("无法从 pubspec.yaml 解析 version: x.y.z+code")
    base_name, pub_code = match.group(1), int(match.group(2))
    state = {}
    if VERSION_STATE.is_file():
        state = json.loads(VERSION_STATE.read_text(encoding="utf-8"))
    last_code = int(state.get("lastVersionCode", pub_code))
    next_code = max(last_code, pub_code) + 1
    version_name = version_name_override or f"{base_name}-tcl.{next_code - pub_code}"
    return next_code, version_name


def write_local_properties(sdk, flutter_root, code, version_name):
    path = CLIENT / "android/local.properties"
    props = {}
    order = []
    if path.is_file():
        for raw in path.read_text(encoding="utf-8").splitlines():
            if "=" in raw and not raw.strip().startswith("#"):
                key = raw.split("=", 1)[0].strip()
                props[key] = raw.split("=", 1)[1]
                order.append(key)
    for key, value in (
        ("sdk.dir", str(sdk)),
        ("flutter.sdk", str(flutter_root)),
        ("tclVersionCode", str(code)),
        ("tclVersionName", version_name),
    ):
        if key not in props:
            order.append(key)
        props[key] = value
    content = "".join(f"{key}={props[key]}\n" for key in order)
    path.write_text(content, encoding="utf-8")


def pid_running_script(pid):
    r = subprocess.run(["ps", "-p", str(pid), "-o", "command="], capture_output=True, text=True)
    return r.returncode == 0 and ("serve_tcl_lan.py" in r.stdout or "streambox-tcl/serve_dist.py" in r.stdout)


def start_lan_server(port):
    state_pid = STATE_DIR / f"serve-{port}.pid"
    candidates = set()
    if state_pid.is_file():
        try:
            candidates.add(int(state_pid.read_text().strip()))
        except ValueError:
            pass
    lsof = subprocess.run(["lsof", "-tiTCP:" + str(port), "-sTCP:LISTEN"], capture_output=True, text=True)
    for token in lsof.stdout.split():
        if token.isdigit():
            candidates.add(int(token))
    for pid in candidates:
        if pid != os.getpid() and pid_running_script(pid):
            os.kill(pid, signal.SIGTERM)
    for _ in range(30):
        remaining = subprocess.run(["lsof", "-tiTCP:" + str(port), "-sTCP:LISTEN"], capture_output=True, text=True).stdout.split()
        if not remaining:
            break
        time.sleep(0.1)
    else:
        fail(f"端口 {port} 被非本脚本服务占用，未停止；请换 --port 或手动处理")

    STATE_DIR.mkdir(parents=True, exist_ok=True)
    log_path = STATE_DIR / f"serve-{port}.log"
    with log_path.open("ab") as log_file:
        proc = subprocess.Popen(
            [sys.executable, str(TOOL_DIR / "serve_tcl_lan.py"), "--port", str(port), "--root", str(DIST)],
            stdin=subprocess.DEVNULL,
            stdout=log_file,
            stderr=subprocess.STDOUT,
            start_new_session=True,
            cwd=str(REPO),
        )
    tmp_pid = state_pid.with_suffix(".tmp")
    tmp_pid.write_text(str(proc.pid))
    tmp_pid.replace(state_pid)
    return proc.pid


def verify_lan_endpoints(base_url, expected_code, apk_name):
    manifest_url = f"{base_url}/update.json"
    data = None
    for _ in range(30):
        try:
            with urllib.request.urlopen(manifest_url, timeout=3) as resp:
                data = json.loads(resp.read().decode("utf-8"))
            break
        except Exception:
            time.sleep(0.2)
    if data is None:
        fail(f"局域网清单不可访问：{manifest_url}（检查 Mac 防火墙/局域网连接）")
    if data.get("versionCode") != expected_code:
        fail(f"清单版本不符：{data.get('versionCode')} != {expected_code}")
    req = urllib.request.Request(f"{base_url}/{apk_name}", headers={"Range": "bytes=0-1023"})
    with urllib.request.urlopen(req, timeout=5) as resp:
        body = resp.read()
        if resp.status != 206 or len(body) != 1024:
            fail(f"APK 分块下载自检失败：status={resp.status} bytes={len(body)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=18082)
    parser.add_argument("--java-home")
    parser.add_argument("--flutter-root")
    parser.add_argument("--sdk")
    parser.add_argument("--version-name", help="覆盖显示版本名，默认 <pubspec基础版本>-tcl.<序号>")
    parser.add_argument("--notes", default="TCL 灵控适配更新：播放页首次返回收起底部操作栏，支持局域网在线升级。")
    args = parser.parse_args()

    signing = read_signing_env()
    java_home, flutter_root, sdk, bt = resolve_toolchain(args)
    version_code, version_name = next_version(args.version_name)

    local_props = CLIENT / "android/local.properties"
    write_local_properties(sdk, flutter_root, version_code, version_name)

    ip = lan_ip()
    base_url = f"http://{ip}:{args.port}"
    env = dict(os.environ)
    env["JAVA_HOME"] = str(java_home)
    env["ANDROID_HOME"] = str(sdk)
    env["ANDROID_SDK_ROOT"] = str(sdk)
    env["PATH"] = str(flutter_root / "bin") + os.pathsep + str(java_home / "bin") + os.pathsep + env.get("PATH", "")
    env.update(signing)

    log(f"=== 构建 StreamBox TCL 包：versionName={version_name} versionCode={version_code} ===")
    log(f"=== 局域网更新清单：{base_url}/update.json ===")
    cmd = [
        str(flutter_root / "bin/flutter"),
        "build", "apk", "--release",
        "--target-platform", "android-arm64,android-arm",
        f"--dart-define=STREAMBOX_UPDATE_URL={base_url}/update.json",
    ]
    subprocess.run(cmd, cwd=str(CLIENT), env=env, check=True)

    built_apk = CLIENT / "build/app/outputs/flutter-apk/app-release.apk"
    if not built_apk.is_file():
        fail(f"构建产物不存在：{built_apk}")

    badging_text = subprocess.run([str(bt / "aapt"), "dump", "badging", str(built_apk)], check=True, capture_output=True, text=True).stdout
    metadata = parse_badging(badging_text)
    if metadata["versionCode"] != version_code or metadata["versionName"] != version_name:
        fail(f"APK 版本号未按预期覆盖：{metadata} != ({version_name}, {version_code})")
    xmltree = subprocess.run([str(bt / "aapt"), "dump", "xmltree", str(built_apk), "AndroidManifest.xml"], check=True, capture_output=True, text=True).stdout
    if "beidouui_icon" not in xmltree:
        fail("APK 缺少 beidouui_icon 灵控卡片声明")

    signing_text = subprocess.run([str(bt / "apksigner"), "verify", "--print-certs", str(built_apk)], check=True, capture_output=True, text=True, env=env).stdout
    cert_sha = parse_certificate(signing_text)
    subprocess.run([str(bt / "zipalign"), "-c", "-p", "4", str(built_apk)], check=True, capture_output=True)

    with zipfile.ZipFile(built_apk) as zf:
        if "assets/streambox_tcl_card.png" not in zf.namelist():
            fail("APK 缺少 assets/streambox_tcl_card.png")

    apk_size = built_apk.stat().st_size
    if not 0 < apk_size < MAX_APK_BYTES:
        fail(f"APK 大小 {apk_size} 超出限制 {MAX_APK_BYTES}")

    DIST.mkdir(parents=True, exist_ok=True)
    apk_name = f"StreamBox-{version_name}.apk"
    target_apk = DIST / apk_name
    shutil.copyfile(built_apk, target_apk)
    for old in DIST.iterdir():
        if re.fullmatch(r"StreamBox-.+-tcl\.\d+\.apk", old.name) and old.name != apk_name:
            old.unlink()

    sha256 = hashlib.sha256(target_apk.read_bytes()).hexdigest()
    manifest = {
        "schemaVersion": 1,
        "platform": "android",
        **metadata,
        "downloadUrl": f"{base_url}/{apk_name}",
        "size": target_apk.stat().st_size,
        "sha256": sha256,
        "certificateSha256": cert_sha,
        "releaseNotes": args.notes[:16000],
        "publishedAt": datetime.now(timezone.utc).isoformat(timespec="seconds"),
    }
    tmp_manifest = DIST / "update.json.tmp"
    tmp_manifest.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    tmp_manifest.replace(DIST / "update.json")

    VERSION_STATE.write_text(
        json.dumps({"lastVersionCode": version_code, "lastVersionName": version_name}, indent=2) + "\n",
        encoding="utf-8",
    )
    server_pid = start_lan_server(args.port)
    verify_lan_endpoints(base_url, version_code, apk_name)

    cert_label = "沿用 ~/.streambox-tcl 固定证书，同证书包可直接覆盖升级"
    log("LAN_UPDATE_READY")
    log(f"APK_PATH={target_apk}")
    log(f"APK_SIZE={target_apk.stat().st_size} bytes ({target_apk.stat().st_size / 1024 / 1024:.2f} MiB)")
    log(f"VERSION={version_name} ({version_code})")
    log(f"CERT_SHA256={cert_sha} ({cert_label})")
    log(f"LAN_DOWNLOAD={base_url}/{apk_name}")
    log(f"LAN_MANIFEST={base_url}/update.json")
    log(f"SERVER_PID={server_pid} (常驻，日志 {STATE_DIR / f'serve-{args.port}.log'})")


if __name__ == "__main__":
    main()
