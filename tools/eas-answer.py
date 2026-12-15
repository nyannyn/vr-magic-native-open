#!/usr/bin/env python3
"""Run an EAS command in a pseudo terminal and answer only the known, safe
credential questions. EAS refuses to create the first signing certificate and
provisioning profile with --non-interactive, so the first build runs this way.

Answered with yes (these reuse or create, never delete):
  - Reuse this distribution certificate?
  - Would you like to reuse the original profile?
  - Generate a new Apple Distribution Certificate / Provisioning Profile?
  - Do you want to log in to your Apple account?  (uses the ASC API key env vars)
Any other question (revoking certificates, paid plans, anything new) stops the
run with an error, so nothing is chosen that nobody approved.
"""
import os, pty, re, select, signal, sys, time

SAFE = [
    r"Reuse this distribution certificate",
    r"Would you like to reuse the original profile",
    r"Generate a new Apple (Distribution Certificate|Provisioning Profile)",
    r"Do you want to log in to your Apple account",
]
ANSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b[()][A-Za-z0-9]|\r")
PROMPT = re.compile(r"(?m)^\?\s+([\s\S]+?)\s*[›»]")

def main(argv):
    pid, fd = pty.fork()
    if pid == 0:
        os.environ["FORCE_COLOR"] = "0"
        # EAS treats any CI=true as --non-interactive, even with a terminal.
        os.environ["CI"] = "false"
        os.execvp(argv[0], argv)
    buf = ""
    seen = 0
    last_answer = 0.0
    while True:
        try:
            r, _, _ = select.select([fd], [], [], 1.0)
        except InterruptedError:
            continue
        if fd in r:
            try:
                data = os.read(fd, 65536)
            except OSError:
                break
            if not data:
                break
            text = data.decode("utf-8", "replace")
            sys.stdout.write(text)
            sys.stdout.flush()
            buf += ANSI.sub("", text)
        # Look for a new question after the last one we handled.
        m = PROMPT.search(buf, seen)
        if m and time.time() - last_answer > 1.5:
            question = m.group(1)
            seen = m.end()
            if any(re.search(p, question) for p in SAFE):
                sys.stdout.write(f"\n[eas-answer] yes -> {question.splitlines()[0]}\n")
                # A confirm prompt submits on "y" by itself; no Enter, so that
                # nothing spills into the next question.
                os.write(fd, b"y")
                last_answer = time.time()
            else:
                sys.stdout.write(f"\n[eas-answer] unexpected question, stopping: {question.splitlines()[0]}\n")
                sys.stdout.flush()
                os.kill(pid, signal.SIGTERM)
                os.waitpid(pid, 0)
                return 2
    _, status = os.waitpid(pid, 0)
    return os.waitstatus_to_exitcode(status)

if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
