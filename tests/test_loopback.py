"""Real loopback TLS+PAM test, using a nonexistent login to verify denial.

No Mac password is requested, stored, logged or guessed. A full successful
login test requires a real client entering its own Mac credentials.
"""
import argparse
import os
import re
import secrets
import signal
import socket
import subprocess
import tempfile
import time
from pathlib import Path

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--server", required=True)
    parser.add_argument("--client", required=True)
    args = parser.parse_args()
    for binary in (args.server, args.client):
        if not Path(binary).is_file():
            parser.error(f"missing binary: {binary}")

    with tempfile.TemporaryDirectory(prefix="macremote-tls-test-") as dirname:
        root = Path(dirname)
        env = dict(os.environ, HOME=str(root), XDG_CONFIG_HOME=str(root),
                   WLOG_LEVEL="INFO")
        # An invalid leftover verifier used to stop startup before TLS negotiation.
        legacy_verifier = root / "Library/Application Support/MacRemote/rdp-ntlm.sam"
        legacy_verifier.parent.mkdir(parents=True)
        legacy_verifier.write_bytes(b"synthetic retired verifier\n")
        legacy_verifier.chmod(0o644)
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]

        with (root / "server.log").open("w") as logfile:
            server_args = [args.server, "serve", "--bind", "127.0.0.1",
                           "--port", str(port)]
            server = subprocess.Popen(
                server_args,
                cwd=root, env=env, stdout=logfile,
                stderr=subprocess.STDOUT, start_new_session=True
            )
            try:
                ready = False
                for _ in range(70):
                    if server.poll() is not None: break
                    try:
                        with socket.create_connection(("127.0.0.1", port), timeout=.15):
                            ready = True
                            break
                    except OSError:
                        time.sleep(.12)
                if not ready:
                    raise RuntimeError("FreeRDP Shadow TLS/PAM listener did not start")

                # Case 1: Deliberately *not* the active user with non-empty password.
                # No real user password, no lockout risk for an existing account.
                password = secrets.token_urlsafe(18)
                base_client_args = [
                    args.client, f"/v:127.0.0.1:{port}",
                    "/cert:ignore", "/sec:tls", "/clipboard", "-gfx",
                    # Keep this TCP-only; the sample client can fail on a
                    # multitransport message before reaching the PAM check.
                    "-multitransport",
                    "/size:1920x1080", "/bpp:32",
                ]
                client = subprocess.run(
                    base_client_args + ["/u:__macremote_invalid_account__", f"/p:{password}"],
                    cwd=root, env=env, stdin=subprocess.DEVNULL,
                    capture_output=True, text=True, timeout=15
                )
                # Case 2: Missing password (reproduces Windows mstsc connecting without saved credentials).
                missing_pw_client = subprocess.run(
                    base_client_args + ["/u:__macremote_invalid_account__", "/p:"],
                    cwd=root, env=env, stdin=subprocess.DEVNULL,
                    capture_output=True, text=True, timeout=15
                )
                # The sample client may exit zero after an orderly RDP error;
                # validate the server-side PAM rejection and error signaling.
                server_text = (root / "server.log").read_text(errors="replace")
                client_text = (
                    client.stdout + "\n" + client.stderr + "\n"
                    + missing_pw_client.stdout + "\n" + missing_pw_client.stderr
                )
                assert "login as '__macremote_invalid_account__' refused" in server_text, (
                    "Expected upstream macOS Shadow PAM username callback not observed"
                )
                assert server_text.count("MacRemote: logon failure notification sent") >= 2, (
                    "Expected RDP logon failure notification for both invalid and missing-password attempts"
                )
                assert "ClientInfo username=present password=present" in server_text
                assert "ClientInfo username=present password=missing" in server_text
                assert "ERRINFO_SERVER_INSUFFICIENT_PRIVILEGES" not in client_text, (
                    "Client must not receive insufficient-privileges error for authentication failures"
                )
                assert all(marker not in client_text for marker in
                           ("FIRST_FRAME_MS", "TEST_LOGIN_FRAME")), (
                    "Unexpected rendered desktop frame despite rejected account"
                )
                assert "MacRemote clipboard: cliprdr channel started" not in server_text, (
                    "Unexpected clipboard session before authentication"
                )
                assert " is activated (" not in server_text, (
                    "Rejected login was recorded as desktop activation"
                )
                assert legacy_verifier.read_bytes() == b"synthetic retired verifier\n"
                print("PASS TLS reached the macOS authentication callback and rejected invalid and missing-password logins")
                print("PASS no desktop pixels or clipboard session for rejected credentials")
                print("PASS leftover verifier had no effect on startup and was preserved")
            finally:
                if server.poll() is None:
                    os.killpg(server.pid, signal.SIGTERM)
                    try:
                        server.wait(timeout=6)
                    except subprocess.TimeoutExpired:
                        os.killpg(server.pid, signal.SIGKILL)
                        server.wait(timeout=5)

if __name__ == "__main__":
    main()
