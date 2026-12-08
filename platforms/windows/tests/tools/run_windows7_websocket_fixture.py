#!/usr/bin/env python3
"""为 Win7 WebSocket 传输测试启动合成 TLS 回环服务，并运行真实客户端。

自动生成临时 CA 与 127.0.0.1 服务端证书，绑定动态端口；客户端退出、超时或失败后
关闭服务并清理临时目录。只使用合成帧和本机回环，不连接真实语音服务。
"""
import argparse
import os
from pathlib import Path
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading

HERE = Path(__file__).resolve().parent
CA_CONFIG = """[req]
distinguished_name = dn
x509_extensions = ca
prompt = no

[dn]
CN = MSIME synthetic WebSocket test CA

[ca]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
"""
SERVER_CONFIG = """[req]
distinguished_name = dn
prompt = no

[dn]
CN = 127.0.0.1

[server]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = IP:127.0.0.1
"""


def find_openssl():
    candidates = []
    configured = os.environ.get("MSIME_OPENSSL")
    if configured:
        candidates.append(configured)
    found = shutil.which("openssl")
    if found:
        candidates.append(found)
    # Windows 的 Git for Windows 自带 OpenSSL；构建机不一定把它的 bin 目录放进 PATH。
    for root in (os.environ.get("ProgramFiles"), os.environ.get("ProgramFiles(x86)"),
                 os.environ.get("ProgramW6432")):
        if not root:
            continue
        candidates.append(str(Path(root) / "Git" / "usr" / "bin" / "openssl.exe"))
        candidates.append(str(Path(root) / "Git" / "mingw64" / "bin" / "openssl.exe"))
    for candidate in candidates:
        path = Path(candidate)
        if path.is_file():
            return path
    return None


def run_openssl(openssl, arguments):
    try:
        subprocess.run([str(openssl), *arguments], check=True, capture_output=True,
                       text=True)
    except subprocess.CalledProcessError as error:
        sys.stderr.write("合成证书生成失败：\n" + (error.stderr or "") + "\n")
        raise


def generate_certificates(openssl, directory):
    ca_config = directory / "ca.cnf"
    server_config = directory / "server.cnf"
    ca_config.write_text(CA_CONFIG, encoding="ascii")
    server_config.write_text(SERVER_CONFIG, encoding="ascii")
    ca_key = directory / "ca-key.pem"
    ca_cert = directory / "ca.pem"
    server_key = directory / "server-key.pem"
    server_request = directory / "server.csr"
    server_cert = directory / "server.pem"
    run_openssl(openssl, ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                          "-keyout", str(ca_key), "-out", str(ca_cert),
                          "-config", str(ca_config)])
    run_openssl(openssl, ["req", "-new", "-newkey", "rsa:2048", "-nodes",
                          "-keyout", str(server_key), "-out", str(server_request),
                          "-config", str(server_config)])
    run_openssl(openssl, ["x509", "-req", "-days", "1", "-sha256",
                          "-in", str(server_request), "-CA", str(ca_cert),
                          "-CAkey", str(ca_key), "-CAcreateserial",
                          "-out", str(server_cert), "-extfile", str(server_config),
                          "-extensions", "server"])
    return ca_cert, server_cert, server_key


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", help="要运行的 windows7-websocket-runtime 可执行文件")
    parser.add_argument("--timeout", type=float, default=75.0,
                        help="客户端运行的超时秒数")
    args = parser.parse_args()

    runtime = Path(args.runtime)
    if not runtime.is_file():
        print(f"Win7 WebSocket 回环测试找不到客户端：{runtime}", file=sys.stderr)
        return 1
    openssl = find_openssl()
    if not openssl:
        print("Win7 WebSocket 回环测试需要 OpenSSL（PATH 或 Git for Windows）",
              file=sys.stderr)
        return 1

    sys.path.insert(0, str(HERE))
    from windows7_websocket_server import Handler, Server

    try:
        with tempfile.TemporaryDirectory(prefix="msime-win7-ws-") as temporary:
            directory = Path(temporary)
            ca_cert, server_cert, server_key = generate_certificates(openssl, directory)
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.minimum_version = ssl.TLSVersion.TLSv1_2
            context.load_cert_chain(str(server_cert), str(server_key))
            server = Server(("127.0.0.1", 0), Handler)
            server.socket = context.wrap_socket(server.socket, server_side=True)
            port = server.server_address[1]
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                print(f"合成 TLS 回环服务：127.0.0.1:{port}")
                # 实际客户端继承 CTest 的 NO_PROXY；手动运行时也显式绕开用户代理。
                environment = os.environ.copy()
                environment["NO_PROXY"] = "127.0.0.1,localhost"
                environment["no_proxy"] = environment["NO_PROXY"]
                completed = subprocess.run(
                    [str(runtime), f"wss://127.0.0.1:{port}", str(ca_cert)],
                    capture_output=True, text=True, encoding="utf-8", errors="replace",
                    timeout=args.timeout, env=environment)
            except subprocess.TimeoutExpired:
                print(f"Win7 WebSocket 客户端在 {args.timeout:g} 秒内未完成", file=sys.stderr)
                return 1
            finally:
                server.shutdown()
                server.server_close()
                thread.join(timeout=5)
            if completed.stdout:
                sys.stdout.write(completed.stdout)
            if completed.stderr:
                sys.stderr.write(completed.stderr)
            return completed.returncode
    except ssl.SSLError as error:
        print(f"合成 TLS 服务启动失败：{error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
