"""The language is chosen correctly, and it changes nothing but the text.

Run: python3 -m unittest discover -s tests

The script works on a throwaway home folder. Commands that would change the real
machine (sudo, docker, nix ...) are replaced by stand-ins that always fail.
"""

import fcntl
import os
import pty
import re
import select
import struct
import subprocess
import tempfile
import termios
import time
import unicodedata
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "wsl-cleaner.sh"
ABSENT = ["sudo", "docker", "nix-store", "nix-collect-garbage", "powershell.exe", "wsl.exe", "uv", "npm", "pnpm", "go", "git"]
JAPANESE = re.compile("[ぁ-んァ-ヶ一-龠]")


def columns(text):
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in text)


def write(path, size=2_000_000, text=None, days=0):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(text.encode() if text is not None else os.urandom(size))
    if days:
        then = time.time() - days * 86400
        os.utime(path, (then, then))


class Sandbox(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        for name in ABSENT:
            write(self.root / "bin" / name, text="#!/bin/sh\nexit 1\n")
            (self.root / "bin" / name).chmod(0o755)

    def home(self, name):
        home = self.root / name
        for app, days in (("old", 40), ("new", 0)):
            write(home / f"work/{app}/Cargo.toml", text="", days=days)
            write(home / f"work/{app}/target/CACHEDIR.TAG", text="# created by cargo\n", days=days)
            write(home / f"work/{app}/target/out", days=days)
        write(home / "work/tool/.venv/pyvenv.cfg", text="")
        write(home / "work/tool/.venv/lib")
        write(home / "work/keep/.venv/pyvenv.cfg", text="")
        write(home / "work/keep/.venv/lib", size=1_500_000)
        write(home / ".cache/pip/wheel")
        (home / ".cargo").mkdir()
        return home

    def env(self, home=None, **extra):
        path = f"{self.root}/bin:/usr/bin:/bin"
        return {"PATH": path, "HOME": str(home or self.root), "TMPDIR": str(self.root), "TERM": "xterm", **extra}

    def run_script(self, *args, home=None, **extra):
        return subprocess.run([str(SCRIPT), *args], env=self.env(home, **extra), stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8")

    def on_terminal(self, answer, *args, home, width=100, **extra):
        """Run on a pseudo-terminal; answer(question) gives the reply to each prompt."""
        pid, fd = pty.fork()
        if pid == 0:
            time.sleep(0.2)  # until the size below is set
            os.execve(SCRIPT, [str(SCRIPT), *args], self.env(home, LC_ALL="C.UTF-8", **extra))
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 50, width, 0, 0))
        out, seen, deadline = b"", 0, time.monotonic() + 60
        while time.monotonic() < deadline:
            if not select.select([fd], [], [], 1)[0]:
                continue
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
            reply = answer(out[seen:].decode("utf-8", "ignore").split("\n")[-1])
            if reply is not None:
                seen = len(out)
                os.write(fd, reply.encode())
        else:
            os.kill(pid, 9)
        os.close(fd)
        status = os.waitpid(pid, 0)[1]
        return os.WEXITSTATUS(status), out.decode("utf-8")


class Choice(Sandbox):
    def shown(self, *args, **env):
        done = self.run_script("--nonsense", *args, **env)
        self.assertEqual(done.returncode, 2, done.stdout)
        return "ja" if "不明な引数です" in done.stdout else "en" if "Unknown argument" in done.stdout else done.stdout

    def test_locale(self):
        for env, want in [
            ({"LANG": "ja_JP.UTF-8"}, "ja"),
            ({"LANG": "en_US.UTF-8"}, "en"),
            ({"LANG": "fr_FR.UTF-8"}, "en"),
            ({"LANG": "C"}, "en"),
            ({"LANG": "C.UTF-8", "LANGUAGE": "ja"}, "en"),
            ({"LANG": "en_US.UTF-8", "LC_MESSAGES": "ja_JP.UTF-8"}, "ja"),
            ({"LANG": "ja_JP.UTF-8", "LC_ALL": "en_US.UTF-8"}, "en"),
            ({"LANG": "en_US.UTF-8", "LANGUAGE": "ja:en"}, "ja"),
        ]:
            with self.subTest(env):
                self.assertEqual(self.shown(**env), want)

    def test_explicit_choice_wins(self):
        self.assertEqual(self.shown("--lang", "ja", LANG="en_US.UTF-8"), "ja")
        self.assertEqual(self.shown("--lang=en", LANG="ja_JP.UTF-8", WSL_CLEANER_LANG="ja"), "en")
        self.assertEqual(self.shown(LANG="ja_JP.UTF-8", WSL_CLEANER_LANG="en"), "en")
        self.assertEqual(self.shown("--lang", "auto", LANG="ja_JP.UTF-8"), "ja")
        self.assertEqual(self.shown(LANG="ja_JP.UTF-8", WSL_CLEANER_LANG="auto"), "ja")

    def test_other_values_are_refused(self):
        for args in (["--lang", "fr"], ["--lang="], ["--lang"]):
            with self.subTest(args):
                done = self.run_script(*args, LANG="C.UTF-8")
                self.assertEqual(done.returncode, 2)
                self.assertIn("--lang must be ja, en or auto", done.stdout)

    def test_help(self):
        for lang, text in (("ja", "使い方:"), ("en", "Usage:")):
            done = self.run_script("--help", "--lang", lang)
            self.assertEqual(done.returncode, 0)
            self.assertIn(text, done.stdout)


class SameWork(Sandbox):
    def both(self, run):
        """run(home, lang) for each language; what is left must be the same."""
        results = {}
        for lang in ("en", "ja"):
            home = self.home(lang)
            code, out = run(home, lang)
            left = sorted(str(p.relative_to(home)) for p in home.rglob("*"))
            results[lang] = (code, left, out)
        self.assertEqual(results["en"][0], results["ja"][0])
        self.assertEqual(results["en"][1], results["ja"][1])
        self.assertIsNone(JAPANESE.search(results["en"][2]))
        self.assertIsNotNone(JAPANESE.search(results["ja"][2]))
        return results

    def test_dry_run_deletes_nothing(self):
        def run(home, lang):
            before = sorted(home.rglob("*"))
            done = self.run_script("--dry-run", "--lang", lang, home=home)
            self.assertEqual(before, sorted(home.rglob("*")))
            return done.returncode, done.stdout

        self.assertIn("何も削除しません", self.both(run)["ja"][2])

    def test_yes(self):
        def run(home, lang):
            done = self.run_script("--yes", home=home, WSL_CLEANER_LANG=lang)
            return done.returncode, done.stdout

        left = self.both(run)["ja"][1]
        self.assertNotIn("work/old/target", left)
        self.assertNotIn(".cache/pip", left)
        self.assertIn("work/new/target/out", left)
        self.assertIn("work/tool/.venv/lib", left)

    def test_answers(self):
        """y removes, a number picks, and everything else keeps."""
        def run(home, lang):
            def answer(line):
                if line.endswith("[y/N] "):
                    return "y\n" if re.search("old build|古いビルド", line) else "n\n"
                return "1\n" if re.search(r"(= none\)|= なし）) $", line) else None

            return self.on_terminal(answer, "--lang", lang, home=home)

        left = self.both(run)["ja"][1]
        self.assertNotIn("work/old/target", left)
        self.assertIn(".cache/pip/wheel", left)
        self.assertNotIn("work/tool/.venv", left)  # the larger one comes first
        self.assertIn("work/keep/.venv/lib", left)


class Layout(Sandbox):
    def test_columns_line_up(self):
        for locale in ("C", "C.UTF-8"):
            for lang in ("en", "ja"):
                done = self.run_script("--dry-run", "--lang", lang, home=self.home(f"{lang}-{locale}"), LC_ALL=locale)
                rows = re.findall(r"^  (?:safe|ask|安全|確認) .*?  (?=[█▏▎▍▌▋▊▉]+·*)", done.stdout, re.M)
                self.assertGreater(len(rows), 3)
                self.assertEqual(len({columns(row) for row in rows}), 1, rows)

    def test_paragraphs_fit_a_narrow_terminal(self):
        out = self.on_terminal(lambda line: "\n" if re.search(r"(\[y/N\]|なし）) $", line) else None,
                               "--lang", "ja", home=self.home("narrow"), width=60)[1]
        plain = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\a]*\a", "", out)
        part = plain[plain.index("ここで容量を空けても"):plain.index("wsl --shutdown")]
        lines = part.splitlines()
        self.assertGreater(len(lines), 2)
        for line in lines:
            self.assertLessEqual(columns(line), 60, line)
            self.assertNotRegex(line, "^ *[、。）]")


if __name__ == "__main__":
    unittest.main()
