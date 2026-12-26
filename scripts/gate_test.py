#!/usr/bin/env python3
"""The merge gate's own test, in throwaway repositories with HOME redirected; scripts/gate.sh runs it as one of its checks.

GateTest: the hook, its installation and hooks/gate-main, with a stub in place of scripts/gate.sh.
ChecksTest: the real scripts/gate.sh --checks on a small tree, with stand-ins for zig, sedn and shellcheck.
CorpusTest: scripts/refresh-corpus.sh in a small package, with a small checkout of clz.
By hand: python3 -B scripts/gate_test.py [GateTest.test_name]
"""

from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parent.parent

STUB_CHECKS = r"""#!/bin/sh
# VERSION
case ${1:-} in
  --toolchain) cat "$HOME/toolchain" ;;
  --checks)
    home=HOMEDIR
    echo run >>"$home/runs"
    env | sort >"$home/env"
    find . -type f | sort >"$home/files"
    cp base "$home/base"
    if [ -e red-early ]; then echo "FAILED red-early (0 s)"; fi
    if [ -e hang ]; then sleep 300 & echo $! >"$home/child"; wait; fi
    if [ -e needs-sedn ] && [ ! -e "$home/sedn" ]; then printf 'skip\tgrammar.edn\tsedn is not installed\n' >>"$GATE_REPORT"; fi
    if [ -e red ] || [ -e "$home/now-red" ]; then echo "FAILED red (0 s)"; exit 1; fi ;;
esac
"""


class Sandbox(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.home = self.tmp / "home"
        self.home.mkdir()

    def lines(self, name):
        path = self.home / name
        return path.read_text().splitlines() if path.exists() else []


class GateTest(Sandbox):
    def setUp(self):
        super().setUp()
        self.repo = self.tmp / "repo"
        self.env = {
            "PATH": os.environ["PATH"], "HOME": str(self.home), "TMPDIR": str(self.tmp),
            "CLZ_READER_GATE_STATE": str(self.tmp / "state"), "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t",
            "GIT_EDITOR": "true", "SECRET_TOKEN": "secret", "CLZ_FUZZ_470": "1",
        }
        (self.home / "toolchain").write_text("tools 1\n")
        subprocess.run(["git", "init", "-qb", "main", str(self.repo)], env=self.env, check=True)
        shutil.copytree(ROOT / "hooks", self.repo / "hooks")
        (self.repo / "scripts").mkdir()
        self.stub()
        self.commit("base")
        self.install()
        self.base = self.head()

    def script(self, name, text):
        path = self.repo / name
        path.write_text(text)
        path.chmod(0o755)

    def stub(self, version="1", red="red"):
        self.script("scripts/gate.sh", STUB_CHECKS.replace("HOMEDIR", f"'{self.home}'").replace("VERSION", version).replace("-e red ]", f"-e {red} ]"))

    def call(self, *args, ok=None, cwd=None):
        p = subprocess.run([str(a) for a in args], cwd=cwd or self.repo, env=self.env, universal_newlines=True,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)
        if ok is not None:
            self.assertEqual(ok, p.returncode == 0, f"{args}: exit {p.returncode}\n{p.stdout}{p.stderr}")
        return p

    def git(self, *args, ok=True, cwd=None):
        return self.call("git", *args, ok=ok, cwd=cwd)

    def install(self, *args, ok=True):
        return self.call(self.repo / "hooks/install", *args, ok=ok)

    def check(self, rev, ok=True, cwd=None):
        """What scripts/gate.sh REV does."""
        return self.call(self.repo / "hooks/gate-main", "run", rev, ok=ok, cwd=cwd)

    def head(self, ref="main"):
        return self.git("rev-parse", ref).stdout.strip()

    def commit(self, *names):
        for name in names:
            (self.repo / name).write_text(name)
        self.git("add", "-A")
        self.git("commit", "-qm", " ".join(names) or "change")

    def branch(self, name, *files, start="main"):
        """A branch with one commit; leaves main checked out."""
        self.git("checkout", "-qb", name, start)
        self.commit(*files)
        self.git("checkout", "-q", "main")
        return self.head(name)

    def runs(self):
        return len(self.lines("runs"))

    def refused(self, *args, says, cwd=None):
        p = self.git(*args, ok=False, cwd=cwd)
        self.assertIn(says, p.stderr)
        self.assertEqual(self.base, self.head())
        return p

    ROUTES = (
        ("merge", "--ff-only", "work"), ("merge", "--no-ff", "--no-edit", "work"), ("merge", "--no-verify", "--no-ff", "--no-edit", "work"),
        ("reset", "-q", "--hard", "work"), ("rebase", "-q", "work"), ("pull", "-q", "--ff-only", ".", "work"),
        ("cherry-pick", "work"), ("update-ref", "refs/heads/main", "work"), ("fetch", "-q", ".", "work:main"),
        ("branch", "-f", "main", "work"), ("push", "-q", ".", "work:main"), ("checkout", "-q", "-B", "main", "work"),
    )

    def by_every_route(self, then):
        for args in self.ROUTES:
            with self.subTest(args=args):
                if args[0] in ("fetch", "branch", "push"):  # these do not touch a branch that is checked out
                    self.git("checkout", "-q", "--detach", self.base)
                then(args)
                for undo in ("merge", "rebase", "cherry-pick"):
                    self.git(undo, "--abort", ok=None)
                self.git("checkout", "-qf", "main")
                self.git("reset", "-q", "--hard", self.base)
                self.assertEqual("", self.git("status", "--porcelain").stdout)

    def test_a_failing_commit_is_refused_by_every_route(self):
        self.branch("work", "red")
        self.assertIn("FAILED: red; the whole log is ", self.check("work", ok=False).stderr)

        def then(args):
            self.assertIn("gate: REFUSED", self.refused(*args, says=" failed: red ").stderr)
        self.by_every_route(then)
        self.assertEqual(1, self.runs())

    def test_a_commit_nobody_checked_is_refused_by_every_route_and_nothing_runs(self):
        work = self.branch("work", "green")

        def then(args):
            self.assertIn("  scripts/gate.sh ", self.refused(*args, says="has not been checked").stderr)
        self.by_every_route(then)
        self.assertIn(f"scripts/gate.sh {work[:7]}", self.refused("merge", "--ff-only", "work", says="REFUSED").stderr)
        self.assertEqual(0, self.runs())

    def test_a_passing_commit_gets_in_by_every_route_after_one_run(self):
        self.branch("work", "green")
        self.check("work")

        def then(args):
            self.git(*args)
            self.assertEqual(self.head("work^{tree}"), self.head("main^{tree}"))
        self.by_every_route(then)
        self.assertIn("passed before", self.check("work").stderr)
        self.assertEqual(1, self.runs())

    def test_commits_on_main_with_and_without_no_verify(self):
        (self.repo / "red").write_text("")
        self.git("add", "red")
        self.refused("commit", "-qm", "red", says="REFUSED")
        p = self.refused("commit", "--no-verify", "-qm", "red", says="REFUSED")
        # the commit exists without a branch, so the printed command works, and the changes are still staged
        self.check(p.stderr.split("scripts/gate.sh ")[1].split()[0], ok=False)
        self.git("mv", "red", "green")
        p = self.refused("commit", "-qm", "green", says="REFUSED")
        self.check(p.stderr.split("scripts/gate.sh ")[1].split()[0])
        self.git("commit", "-qm", "green")

    def test_a_push_from_another_clone(self):
        clone = self.tmp / "clone"
        self.git("clone", "-q", self.repo, clone)
        self.git("config", "receive.denyCurrentBranch", "ignore")
        (clone / "red").write_text("")
        self.git("add", "red", cwd=clone)
        self.git("commit", "-qm", "red", cwd=clone)
        self.refused("push", "-q", "origin", "main", says="has not been checked", cwd=clone)
        self.git("mv", "red", "green", cwd=clone)
        self.git("commit", "-q", "--amend", "-m", "green", cwd=clone)
        self.check("main", cwd=clone)
        self.git("push", "-q", "origin", "main", cwd=clone)
        self.assertEqual(self.head(), self.git("rev-parse", "main", cwd=clone).stdout.strip())

    def test_a_worktree_on_an_old_branch_and_the_git_directory_have_the_gate_too(self):
        self.git("checkout", "-q", "--orphan", "old")
        self.git("rm", "-rqf", ".")
        self.commit("old")
        self.git("checkout", "-q", "main")
        self.branch("work", "green")
        self.git("worktree", "add", "-q", self.tmp / "other", "old")
        for cwd in (self.tmp / "other", self.repo / ".git"):
            self.refused("update-ref", "refs/heads/main", "work", says="has not been checked", cwd=cwd)
        self.check("work")
        self.git("update-ref", "refs/heads/main", "work", cwd=self.tmp / "other")

    def test_the_printed_recovery_restores_the_files(self):
        self.branch("work", "green")
        for args in (["merge", "--ff-only", "work"], ["merge", "--no-ff", "--no-edit", "work"]):
            with self.subTest(args=args):
                p = self.refused(*args, says="REFUSED")
                line = next(s for s in p.stderr.splitlines() if ("read-tree" if "--ff-only" in args else "merge --abort") in s)
                self.git(*line.split("gate:")[1].split("after")[0].split()[1:])
                self.assertEqual("", self.git("status", "--porcelain").stdout)
                self.assertFalse((self.repo / "green").exists())

    def test_a_rollback_and_other_branches_need_no_run(self):
        self.branch("work", "green")
        self.check("work")
        self.git("merge", "-q", "--ff-only", "work")
        self.branch("wild", "red")
        self.git("reset", "-q", "--hard", self.base)
        self.git("update-ref", "refs/heads/other", "wild")
        self.git("branch", "-D", "other")
        self.assertEqual(self.base, self.head())
        self.assertEqual(1, self.runs())

    def test_packing_refs_moves_nothing_and_runs_nothing(self):
        for args in (("pack-refs", "--all"), ("gc", "-q"), ("pack-refs", "--all")):
            self.git(*args)
        self.assertEqual(self.base, self.head())
        self.assertEqual(0, self.runs())

    def test_main_is_not_deleted_renamed_over_or_made_an_alias(self):
        work = self.branch("work", "green")
        self.git("checkout", "-q", "--detach")
        for packed in (False, True):
            with self.subTest(packed=packed):
                if packed:
                    self.git("pack-refs", "--all")
                self.refused("branch", "-D", "main", says="main is not deleted")
                self.refused("update-ref", "-d", "refs/heads/main", self.base, says="main is not deleted")
                self.refused("symbolic-ref", "refs/heads/main", "refs/heads/work", says="another name")
                self.refused("update-ref", "refs/heads/Main", "work", says="ignores case")
        p = self.refused("branch", "-M", "work", "main", says="renamed branch is gone")
        self.assertIn(f"git branch NAME {work}", p.stderr)

    def test_main_is_not_renamed_and_the_printed_command_brings_its_log_back(self):
        self.branch("work", "green")
        log, branches = self.git("reflog", "show", "main").stdout, self.git("branch").stdout
        self.assertIn("base", log)
        renamed = self.repo / ".git/logs/refs/.tmp-renamed-log"
        for packed in (False, True):
            if packed:
                self.git("pack-refs", "--all")
            for args in (("-m", "main", "other"), ("-m", "other"), ("-M", "main", "work")):
                with self.subTest(args=args, packed=packed):
                    p = self.refused("branch", *args, says="main is not deleted")
                    self.assertTrue(renamed.exists(), "git has taken the log away before it asks the hook")
                    self.assertNotIn("git branch NAME", p.stderr)
                    self.assertNotIn("verified", p.stderr)
                    self.call("sh", "-c", next(s for s in p.stderr.splitlines() if ".tmp-renamed-log" in s).split("gate:")[1], ok=True)
                    self.assertEqual(log, self.git("reflog", "show", "main").stdout)
                    self.assertEqual(branches, self.git("branch").stdout)
                    self.assertFalse(renamed.exists())
        # another branch over main, from main's own commit, and while main has no log
        self.git("branch", "same")
        self.git("checkout", "-q", "--detach")
        for name, tip in (("same", self.base), ("work", self.head("work"))):
            with self.subTest(name):
                p = self.refused("branch", "-M", name, "main", says=f"git branch NAME {tip} && rm")
                line = next(s for s in p.stderr.splitlines() if "git branch NAME" in s)
                self.call("sh", "-c", line.split("gate:")[1].replace("NAME", name), ok=True)
                self.assertEqual(tip, self.head(name))
                self.assertFalse(renamed.exists())
                (self.repo / ".git/logs/refs/heads/main").unlink(missing_ok=True)

    def update_refs(self, *lines, ok=None):
        return self.call("sh", "-c", 'printf "%s\\n" "$@" | git update-ref --stdin', "sh", *lines, ok=ok)

    def test_a_transaction_that_only_verifies_main_goes_through(self):
        self.branch("work", "green")
        zeros = "0" * 40
        for packed in (False, True):
            if packed:
                self.git("pack-refs", "--all")
            for name in ("refs/heads/main", "HEAD"):
                with self.subTest(name, packed=packed):
                    self.update_refs(f"verify {name} {self.base}", f"update refs/heads/new {self.base}", ok=True)
                    self.assertEqual(self.base, self.head("new"))
                    self.git("branch", "-D", "new")
            for line in (f"delete refs/heads/main {self.base}", "delete refs/heads/main", f"update refs/heads/main {zeros} {self.base}"):
                with self.subTest(line, packed=packed):
                    self.assertIn("main is not deleted", self.update_refs(line, "create refs/heads/new work", ok=False).stderr)
                    self.assertEqual(self.base, self.head())
            with self.subTest("another ref is deleted with it", packed=packed):
                self.git("branch", "old")
                p = self.update_refs(f"verify refs/heads/main {self.base}", "delete refs/heads/old", ok=False)
                self.assertIn("main is not deleted", p.stderr)
                self.assertIn("Verify main in a transaction of its own", p.stderr)
                self.assertEqual(self.head("old"), self.base)
                self.git("branch", "-D", "old")

    def test_main_is_not_deleted_where_refs_are_stored_otherwise(self):
        self.git("pack-refs", "--all")
        packed = self.repo / ".git/packed-refs"
        packed.rename(self.tmp / "packed-refs")
        packed.symlink_to(self.tmp / "packed-refs")
        for command in ("delete", "verify"):
            with self.subTest(command, refs="behind a symbolic link"):
                p = self.update_refs(f"{command} refs/heads/main {self.base}", ok=False)
                self.assertIn("main is not deleted", p.stderr)
                self.assertEqual(command == "verify", "Leave the verify out" in p.stderr)
                self.assertEqual(self.base, self.head())
        packed.unlink()
        (self.tmp / "packed-refs").rename(packed)
        if self.git("refs", "migrate", "--ref-format=reftable", ok=None).returncode != 0:
            return  # a git older than 2.46
        self.assertEqual("reftable", self.git("rev-parse", "--show-ref-format").stdout.strip())
        for command in ("delete", "verify"):
            with self.subTest(command, refs="in a reftable"):
                p = self.update_refs(f"{command} refs/heads/main {self.base}", ok=False)
                self.assertIn("main is not deleted", p.stderr)
                self.assertIn("Leave the verify out", p.stderr)
                self.assertNotIn("in a transaction of its own", p.stderr)
                self.assertEqual(self.base, self.head())
        self.git("checkout", "-q", "--detach")
        self.refused("branch", "-D", "main", says="main is not deleted")

    def test_a_skipped_check_is_printed_each_time_and_tried_again(self):
        work = self.branch("work", "needs-sedn")
        said = "gate:   skipped grammar.edn: sedn is not installed"
        self.assertIn(said, self.check("work").stderr)
        self.assertIn(said, self.git("merge", "--ff-only", "work").stderr)
        self.assertEqual(work, self.head())
        self.check("work")
        self.assertEqual(2, self.runs(), "a partial record is no answer to a new run")
        (self.home / "sedn").write_text("")
        self.assertNotIn("skipped", self.check("work").stderr)
        self.assertIn("passed before", self.check("work").stderr)
        self.assertEqual(3, self.runs())
        self.git("reset", "-q", "--hard", self.base)
        self.assertNotIn("skipped", self.git("merge", "--ff-only", "work").stderr)

    def test_a_partial_pass_is_dropped_when_a_later_run_fails(self):
        self.branch("work", "needs-sedn")
        self.check("work")
        (self.home / "now-red").write_text("")
        self.check("work", ok=False)
        self.refused("merge", "--ff-only", "work", says=" failed: red ")

    def test_a_run_that_hangs_is_ended_with_its_children_and_refused(self):
        self.branch("work", "red-early", "hang")
        self.env["CLZ_READER_GATE_LIMIT"] = "2"
        self.assertIn("FAILED: red-early, not done within 2 s", self.check("work", ok=False).stderr)
        self.assertRaises(ProcessLookupError, os.kill, int(self.lines("child")[0]), 0)
        self.refused("merge", "--ff-only", "work", says="not done within 2 s")

    def test_an_interrupted_run_records_nothing_and_lets_go(self):
        self.branch("work", "hang")
        p = subprocess.Popen([str(self.repo / "hooks/gate-main"), "run", "work"], cwd=self.repo, env=self.env, start_new_session=True,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.time() + 20
        while not self.lines("child") and time.time() < deadline:
            time.sleep(0.05)
        os.killpg(p.pid, signal.SIGINT)
        self.assertNotEqual(0, p.wait(timeout=20))
        self.assertEqual([], list((self.tmp / "state/records").iterdir()))
        self.assertFalse((self.tmp / "state/work").exists())
        self.assertRaises(ProcessLookupError, os.kill, int(self.lines("child")[0]), 0)

    def test_two_runs_at_once_take_turns(self):
        self.branch("work", "green")
        both = [subprocess.Popen([str(self.repo / "hooks/gate-main"), "run", "work"], cwd=self.repo, env=self.env,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) for _ in range(2)]
        self.assertEqual([0, 0], [p.wait(timeout=60) for p in both])
        self.assertEqual(1, self.runs(), "the second one answers from the first one's record")

    def test_other_tools_ask_for_a_new_run(self):
        self.branch("work", "green")
        self.check("work")
        (self.home / "toolchain").write_text("tools 2\n")
        self.refused("merge", "--ff-only", "work", says="has not been checked")
        (self.home / "toolchain").write_text("")
        self.refused("update-ref", "refs/heads/main", "work", says="cannot tell which checks")
        self.assertIn("does not name its toolchain", self.check("work", ok=False).stderr)

    def test_a_run_sees_the_commit_alone_in_an_environment_of_its_own(self):
        self.git("checkout", "-qb", "work")
        # attributes that git archive and a checkout would follow
        (self.repo / ".gitattributes").write_text("green export-ignore\nbase text eol=crlf\n")
        (self.repo / "base").write_text("a line\n")
        self.commit("green")
        (self.repo / "red").write_text("only in the checkout")
        (self.repo / "green").unlink()
        self.check("work")
        self.assertIn("./green", self.lines("files"))
        self.assertNotIn("./red", self.lines("files"))
        self.assertEqual(b"a line\n", (self.home / "base").read_bytes())
        env = dict(line.split("=", 1) for line in self.lines("env") if "=" in line)
        self.assertEqual([], [k for k in env if k.startswith("GIT_") and k != "GIT_CEILING_DIRECTORIES" or k in ("SECRET_TOKEN", "CLZ_FUZZ_470")])
        self.assertEqual(str(self.tmp / "state/work/home"), env["HOME"])
        self.assertFalse((self.tmp / "state/work").exists())

    def test_an_export_that_fails_refuses(self):
        self.branch("work", "green")
        blob = self.head("work:green")
        (self.repo / ".git/objects" / blob[:2] / blob[2:]).unlink()
        self.assertIn("cannot export", self.check("work", ok=False).stderr)
        self.assertEqual(0, self.runs())
        self.refused("update-ref", "refs/heads/main", "work", says="has not been checked")

    def test_a_replacement_ref_does_not_stand_in_for_what_moves(self):
        red = self.branch("work", "red")
        good = self.branch("good", "green")
        self.check("good")
        for shown in (good, self.base):  # a checked commit, and one that would make the move a rollback
            with self.subTest(shown=shown):
                self.git("replace", "-f", red, shown)
                self.refused("update-ref", "refs/heads/main", "work", says="REFUSED")
                self.assertIn("FAILED", self.check("work", ok=False).stderr)
                self.git("replace", "-d", red)

    def test_a_graft_does_not_turn_a_move_into_a_rollback(self):
        red = self.branch("work", "red")
        (self.repo / ".git/info/grafts").write_text(f"{self.base} {red}\n")
        self.refused("update-ref", "refs/heads/main", "work", says="has not been checked")

    def test_a_branch_that_changes_the_checks_is_judged_by_mains_too(self):
        self.git("checkout", "-qb", "work")
        self.script("scripts/gate.sh", "#!/bin/sh\necho none\n")  # lets everything through
        self.commit("red")
        self.git("checkout", "-q", "main")
        self.check("work", ok=False)
        self.refused("merge", "--ff-only", "work", says="failed, judged by scripts/gate.sh")

        self.git("checkout", "-qf", "-b", "strict", "main")
        self.stub("2", red="green")
        self.commit("green")
        self.git("checkout", "-q", "main")
        self.check("strict", ok=False)  # green for main's checks, red for its own
        self.refused("merge", "--ff-only", "strict", says="failed, judged by scripts/gate.sh")

        self.git("checkout", "-qf", "-b", "good", "main")
        self.stub("3")
        self.commit("fine")
        self.git("checkout", "-q", "main")
        before = self.runs()
        self.check("good")
        self.assertEqual(before + 2, self.runs())
        self.git("merge", "-q", "--ff-only", "good")
        self.assertEqual(self.head("good"), self.head())

    def test_a_branch_that_drops_the_hook_or_the_checks_is_refused(self):
        self.git("checkout", "-qb", "work")
        for name in ("hooks/reference-transaction", "hooks/gate-main"):
            self.script(name, "#!/bin/sh\nexit 0\n")
        self.commit("red")
        self.git("checkout", "-q", "main")
        # git has written the branch's hooks to the checkout when it asks for this one
        self.refused("merge", "--ff-only", "work", says="has not been checked")
        self.git("reset", "-q", "--hard")
        self.git("checkout", "-qb", "bare", "main")
        self.git("rm", "-q", "scripts/gate.sh")
        self.commit("bare-file")
        self.git("checkout", "-q", "main")
        self.check("bare", ok=False)
        self.refused("merge", "--ff-only", "bare", says="has no scripts/gate.sh")

    def test_the_gate_holds_while_main_has_no_gate_of_its_own(self):
        self.git("rm", "-q", "--cached", "hooks/gate-main")
        self.git("-c", "core.hooksPath=/dev/null", "commit", "-qm", "main without the gate")
        self.base = self.head()
        self.git("checkout", "-qf", "main")
        self.branch("work", "red")
        self.refused("merge", "--ff-only", "work", says="has not been checked")

    def test_the_install_check(self):
        config = (self.repo / ".git/config").read_text()
        self.assertIn("is in force", self.install("--check").stdout)
        objects = self.git("count-objects", "-v").stdout
        self.install("--check")
        self.assertEqual(objects, self.git("count-objects", "-v").stdout, "the probe leaves nothing behind")

        installed = self.repo / ".git/hooks/reference-transaction"
        kept = installed.read_text()
        for name in ("reference-transaction", "gate-main"):
            self.script(f"hooks/{name}", "#!/bin/sh\nexit 0\n")
        self.install()
        self.assertEqual(kept, installed.read_text(), "a branch's hooks do not go live")
        self.git("checkout", "-q", "hooks")
        installed.write_text("#!/bin/sh\nexit 0\n")
        self.assertIn("lets an unchecked commit through", self.install("--check", ok=False).stderr)
        self.assertIn("is another hook; it is left alone", self.install(ok=False).stderr)
        self.assertEqual("#!/bin/sh\nexit 0\n", installed.read_text())
        installed.write_text("#!/bin/sh\nexit 1\n")
        self.assertIn("not as the merge gate does", self.install("--check", ok=False).stderr)
        installed.write_text(kept + "# older\n")
        self.assertIn("is not main's hooks/reference-transaction", self.install("--check", ok=False).stderr)
        installed.unlink()
        self.assertIn("there is no", self.install("--check", ok=False).stderr)
        self.install()
        self.install("--check")
        self.assertEqual(config, (self.repo / ".git/config").read_text())

        self.git("config", "core.hooksPath", self.tmp / "mine")
        self.assertIn("core.hooksPath is", self.install("--check", ok=False).stderr)
        self.assertIn("core.hooksPath is", self.install(ok=False).stderr)

    def test_scripts_gate_sh_runs_mains_driver_on_the_commit_of_the_caller(self):
        self.branch("work", "green")
        real = ROOT / "scripts/gate.sh"
        self.assertIn("passed in", self.call(real, "work", ok=True).stderr)
        self.assertEqual(1, self.runs())
        self.assertIn("is not a commit", self.call(real, "nowhere", ok=False).stderr)
        self.assertIn("usage", self.call(real, "--what", ok=False).stderr)
        self.git("merge", "-q", "--ff-only", "work")


FAKE = {
    "zig": r"""case "$1 ${2:-}" in
  "fmt "*) [ ! -e "$CTL/fmt" ] ;;
  "build test") cat "$CTL/unit"; [ ! -e "$CTL/unit-red" ] ;;
  "build fuzz-tape") case "$*" in
      *"--fault all"*) [ -e "$CTL/fault-short" ] || echo "each of 15 faults was caught"; [ ! -e "$CTL/fault-red" ] ;;
      *) [ -e "$CTL/fuzz-short" ] || echo "ok: 200000 cases (1 edge-placed)"; [ ! -e "$CTL/fuzz-red" ] ;;
    esac ;;
  "build-exe "*) case "$*" in *arm-linux*) [ ! -e "$CTL/exe32" ] ;; *aarch64*) [ ! -e "$CTL/arm64" ] ;;
      *s390x*) [ -e "$CTL/big-other" ] || echo "error: this assumes little-endian"; [ -e "$CTL/big-ok" ] ;; *) [ ! -e "$CTL/exe64" ] ;; esac ;;
  "test "*) case "$*" in *arm-linux*) [ ! -e "$CTL/test32" ] ;; *) [ ! -e "$CTL/test64" ] ;; esac ;;
  *) echo "zig $*: unexpected"; exit 1 ;;
esac""",
    "sedn": '[ ! -e "$CTL/edn" ]',
    "shellcheck": '[ ! -e "$CTL/shellcheck" ]',
}
BUILD_ZIG = 'const test_files = [_][]const u8{\n    "test/a_test.zig",\n    "test/b_test.zig",\n};\n'
RAN = "+- run test 11 pass (11 total) 2s MaxRSS:18M"


class ChecksTest(Sandbox):
    def setUp(self):
        super().setUp()
        self.tree, self.ctl, self.bin = (self.tmp / n for n in ("tree", "ctl", "bin"))
        for d in (self.tree / "src", self.tree / "test", self.tree / "scripts", self.tree / "hooks", self.ctl, self.bin):
            d.mkdir(parents=True)
        for name, body in FAKE.items():
            (self.bin / name).write_text(f"#!/bin/sh\n{body}\n")
            (self.bin / name).chmod(0o755)
        # a PATH without this machine's own zig, sedn and shellcheck
        for tool in "sh bash cat head tail tr sed grep find sort date mktemp rm mkdir dirname env uname wc sandbox-exec".split():
            found = shutil.which(tool)
            if found:
                (self.bin / tool).symlink_to(found)
        (self.bin / "python3").symlink_to(sys.executable)
        for name, text in {
            "build.zig": BUILD_ZIG, "src/root.zig": "// test\n", "test/a_test.zig": 'test "a" {}\n',
            "test/b_test.zig": 'test "b" {\n    const pool = WorkPool.create();\n}\n', "grammar.edn": "{}\n", "hooks/h": "#!/bin/sh\necho h\n",
            "scripts/s.sh": "#!/usr/bin/env bash\n[[ a ]]\n",
            "scripts/gate_test.py": "import unittest\n\n\nclass T(unittest.TestCase):\n    def test_a(self):\n        pass\n\n\nunittest.main()\n",
        }.items():
            (self.tree / name).write_text(text)
        self.report = self.tmp / "report"
        self.unit("; 22/22 tests passed")

    def unit(self, tests, lines=(RAN, RAN)):
        (self.ctl / "unit").write_text("\n".join([f"Build Summary: 5/5 steps succeeded{tests}", "test success", *lines]) + "\n")

    def checks(self, ok, *names):
        """Runs the checks; returns those that failed."""
        self.report.write_text("")
        (self.tmp / "t").mkdir(exist_ok=True)
        env = {"PATH": str(self.bin), "HOME": str(self.home), "TMPDIR": str(self.tmp / "t"), "CTL": str(self.ctl), "GATE_REPORT": str(self.report),
               "ZIG_LOCAL_CACHE_DIR": str(self.tmp / "warm")}
        p = subprocess.run(["/bin/sh", str(ROOT / "scripts/gate.sh"), "--checks", *names], cwd=self.tree, env=env, universal_newlines=True,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120)
        self.assertEqual(ok, p.returncode == 0, p.stdout + p.stderr)
        self.out, self.err = p.stdout, p.stderr
        self.assertEqual([], list((self.tmp / "t").iterdir()), "the temporary folder is removed")
        return [line.split()[1] for line in p.stdout.splitlines() if line.startswith("FAILED ")]

    def skips(self):
        return [line.split("\t")[1] for line in self.report.read_text().splitlines()]

    def test_a_good_tree_passes_with_every_check_and_nothing_to_report(self):
        self.assertEqual([], self.checks(True))
        self.assertEqual("lists fmt shell edn targets gate fuzz test".split(), [s.split()[1] for s in self.out.splitlines() if s.startswith("ok ")])
        self.assertEqual([], self.skips())
        self.assertIn("1 test files start a WorkPool", self.out)

    def test_each_check_fails_the_run_on_its_own(self):
        for control, name in {"fmt": "fmt", "shellcheck": "shell", "edn": "edn", "exe64": "targets", "exe32": "targets", "arm64": "targets", "big-ok": "targets", "big-other": "targets", "test64": "targets",
                              "test32": "targets", "fuzz-red": "fuzz", "fuzz-short": "fuzz", "fault-red": "fuzz", "fault-short": "fuzz", "unit-red": "test"}.items():
            with self.subTest(control):
                (self.ctl / control).write_text("")
                self.assertEqual([name], self.checks(False))
                self.assertIn(f"FAILED {name} ", self.err)
                (self.ctl / control).unlink()

    def test_a_bad_file_fails_the_run(self):
        for name, text, check in (
            ("test/new_test.zig", "", "lists"), ("src/tape.zig", 'const a = 1;\ntest "in src" {}\n', "lists"), ("test/os_lib.zig", "test {\n}\n", "lists"),
            ("build.zig", BUILD_ZIG.replace('    "test/b', '    // "test/b'), "lists"), ("hooks/bad", "#!/bin/sh\nif true; then\n", "shell"),
            ("scripts/bad.sh", "#!/usr/bin/env bash\nif true; then\n", "shell"), ("scripts/nameless.sh", "echo\n", "shell"),
            ("scripts/gate_test.py", "raise SystemExit(1)\n", "gate"), ("scripts/gate_test.py", "print('nothing')\n", "gate"),
        ):
            with self.subTest(name, text=text):
                path = self.tree / name
                kept = path.read_text() if path.exists() else None
                path.write_text(text)
                self.assertEqual([check], self.checks(False, "lists", "shell", "gate"))
                path.unlink() if kept is None else path.write_text(kept)
        (self.tree / "grammar.edn").unlink()
        self.assertEqual(["edn"], self.checks(False))

    def test_tests_that_did_not_run_are_a_failure(self):
        for tests, lines in (
            ("", ()), ("; 0/0 tests passed", ()), ("; 11/11 tests passed", (RAN,)),
            ("", ("+- run test cached", "+- run test cached")),  # what a warm cache answers, with exit 0
            ("; 11/11 tests passed", (RAN, "+- run test cached")),
        ):
            with self.subTest(tests, lines=lines):
                self.unit(tests, lines)
                self.assertEqual(["test"], self.checks(False, "test"))
        self.unit("; 21/22 tests passed (1 failed)", ["error: 'a_test.test.a' failed:", *["|  +- compile test"] * 60])
        (self.ctl / "unit-red").write_text("")
        self.assertEqual(["test"], self.checks(False, "test"))
        self.assertIn("  | error: 'a_test.test.a' failed:", self.err)
        (self.ctl / "unit-red").unlink()
        self.unit("; 21/22 tests passed (1 skipped)", (RAN, "+- run test 10 pass, 1 skip (11 total) 5s MaxRSS:8M"))
        self.assertEqual([], self.checks(True, "test"))
        self.assertEqual(["zig build test"], self.skips())

    def test_a_missing_tool_fails_or_is_reported(self):
        for tool, failed, skipped in (("zig", ["fmt", "targets", "fuzz", "test"], []), ("python3", ["gate"], []),
                                      ("sedn", [], ["grammar.edn"]), ("shellcheck", [], ["shellcheck"])):
            with self.subTest(tool):
                (self.bin / tool).rename(self.tmp / tool)
                self.assertEqual(failed, self.checks(not failed))
                self.assertEqual(skipped, self.skips())
                for name in skipped:
                    self.assertIn(f"SKIPPED {name}: ", self.err)
                (self.tmp / tool).rename(self.bin / tool)

    def test_the_callers_zig_cache_does_not_answer(self):
        (self.bin / "zig").write_text('#!/bin/sh\necho "local cache: $ZIG_LOCAL_CACHE_DIR"\n')
        self.checks(False, "fuzz")
        self.assertRegex(self.out, r"local cache: .*/clz-reader-checks\.\w+/zig-cache")

    def test_an_unknown_name_is_an_error(self):
        self.checks(False, "tset")
        self.assertIn("no check is called tset", self.err)

    def test_on_macos_builds_cannot_write_to_the_home_folder_or_reach_the_network(self):
        if sys.platform != "darwin":
            return  # nothing confines them there, and gate.sh says so
        (self.bin / "curl").symlink_to("/usr/bin/curl")
        (self.bin / "zig").write_text('#!/bin/sh\necho x >"$HOME/escaped"; echo x >"$ZIG_LOCAL_CACHE_DIR/inside" && echo wrote inside\n'
                                      'curl -sS -m 5 http://192.0.2.1/\n')
        self.assertEqual(["fuzz"], self.checks(False, "fuzz"))
        self.assertFalse((self.home / "escaped").exists())
        self.assertIn("wrote inside", self.out)
        self.assertRegex(self.out, r"curl: \(7\)")


class CorpusTest(Sandbox):
    """scripts/refresh-corpus.sh, a copy of it in a small package, with a small checkout of clz."""

    def setUp(self):
        super().setUp()
        self.package, self.clz = self.tmp / "package", self.tmp / "clz"
        self.put(self.package, {"test/corpus_lib.zig": "pub const FILES: usize = 1;\n", "test/corpus/SOURCE": "Commit: old\n",
                                "test/corpus/src/clj/gone.clj": "1", "test/corpus/test/clojure/kept.clj": "1"})
        (self.package / "scripts").mkdir()
        shutil.copy(ROOT / "scripts/refresh-corpus.sh", self.package / "scripts")
        self.put(self.clz, {"src/clj/a.clj": "a", "src/clj/deep/b.cljc": "b", "src/clj/c.txt": "c", "test/clojure/kept.clj": "2",
                            "other/d.clj": "d", ".gitignore": "*.o\nlocal.clj\n"})
        self.git("init", "-qb", "main")
        self.git("add", "-A")
        self.git("commit", "-qm", "base")

    def put(self, root, files):
        for name, text in files.items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_text(text)

    def run_in(self, *args):
        env = {"PATH": os.environ["PATH"], "HOME": str(self.home), "TMPDIR": str(self.tmp / "t"), "GIT_CONFIG_GLOBAL": "/dev/null",
               "GIT_CONFIG_SYSTEM": "/dev/null", "GIT_CEILING_DIRECTORIES": str(self.tmp), "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
               "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
        (self.tmp / "t").mkdir(exist_ok=True)
        return subprocess.run([str(a) for a in args], cwd=self.tmp, env=env, universal_newlines=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)

    def git(self, *args):
        p = self.run_in("git", "-C", self.clz, *args)
        self.assertEqual(0, p.returncode, p.stderr)
        return p.stdout.strip()

    def files(self):
        return {str(p.relative_to(self.package)): p.read_text() for p in self.package.rglob("*") if p.is_file()}

    def refresh(self, *args):
        p = self.run_in("bash", self.package / "scripts/refresh-corpus.sh", *args)
        self.assertEqual([], list((self.tmp / "t").iterdir()), "the temporary folder is removed")
        return p

    def test_a_clean_checkout_replaces_files_source_and_count_together(self):
        script = self.files()["scripts/refresh-corpus.sh"]
        # what git does not list in its status is not in the commit that SOURCE names
        self.put(self.clz, {"src/clj/local.clj": "ignored", "src/clj/x.o": "ignored"})
        p = self.refresh(self.clz)
        self.assertEqual(0, p.returncode, p.stderr)
        self.assertEqual({
            "scripts/refresh-corpus.sh": script, "test/corpus_lib.zig": "pub const FILES: usize = 3;\n",
            "test/corpus/SOURCE": f"Repository: https://fg.jo/art/clz\nCommit: {self.git('rev-parse', 'HEAD')}\nCopied paths: src/clj, test/clojure\n",
            "test/corpus/src/clj/a.clj": "a", "test/corpus/src/clj/deep/b.cljc": "b", "test/corpus/src/clj/c.txt": "c", "test/corpus/test/clojure/kept.clj": "2",
        }, self.files())

    def test_a_dirty_checkout_or_none_changes_nothing(self):
        before = self.files()
        plain = self.tmp / "plain"
        self.put(plain, {"src/clj/a.clj": "a", "test/clojure/b.clj": "b"})

        def refused(why, says, *args):
            with self.subTest(why):
                p = self.refresh(*args)
                self.assertNotEqual(0, p.returncode)
                self.assertIn(says, p.stderr)
                self.assertEqual(before, self.files())

        refused("no argument", "usage:")
        refused("no such folder", "No such file", self.tmp / "nowhere")
        refused("not a checkout", "not a clz git checkout", plain)
        self.put(self.clz, {"src/clj/new.clj": "n"})
        refused("an untracked file", "must be clean", self.clz)
        (self.clz / "src/clj/new.clj").unlink()
        self.put(self.clz, {"src/clj/a.clj": "changed"})
        refused("a changed file", "must be clean", self.clz)
        self.git("add", "-A")
        refused("a staged file", "must be clean", self.clz)
        self.git("reset", "-q", "--hard")
        self.git("rm", "-qr", "test/clojure")
        self.git("commit", "-qm", "no tests")
        refused("a folder is missing", "missing clz directory: test/clojure", self.clz)


def run_all():
    """Every test, several at once: they wait for git most of the time, and each has its own folder and environment."""
    def cases(suite):
        for t in suite:
            yield from cases(t) if isinstance(t, unittest.TestSuite) else (t,)

    def one(case):
        result = unittest.TestResult()
        case.run(result)
        return result
    began = time.time()
    with ThreadPoolExecutor(8) as pool:
        results = list(pool.map(one, cases(unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__]))))
    bad = [entry for r in results for entry in r.failures + r.errors]
    for case, trace in bad:
        print(f"FAIL: {case}\n{trace}")
    print(f"Ran {sum(r.testsRun for r in results)} tests in {time.time() - began:.0f}s: {len(bad)} failed")
    return 1 if bad or not all(r.wasSuccessful() for r in results) else 0


if __name__ == "__main__":
    if len(sys.argv) > 1:
        unittest.main()
    sys.exit(run_all())
