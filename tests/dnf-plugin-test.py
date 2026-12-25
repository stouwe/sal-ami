#!/usr/bin/env python3
"""Tests distros/amazonlinux/dnf-plugin.py with a made-up dnf. tests/guest-checks.sh tries it with the real one.
Usage: tests/dnf-plugin-test.py"""
import importlib.util
import os
import sys
import tempfile
import types
import unittest

PLUGIN = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../distros/amazonlinux/dnf-plugin.py")


class PluginTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.cache = os.path.join(tmp.name, "dnf")
        self.calls = calls = []

        class Sack:
            def load_repo(self, repo, build_cache=False, load_filelists=False, load_presto=False):
                calls.append((repo, build_cache, load_filelists, load_presto))
                return "loaded"
        self.Sack = Sack
        dnf = types.ModuleType("dnf")
        dnf.Plugin = type("Plugin", (), {"__init__": lambda self, base, cli: setattr(self, "base", base)})
        dnf.sack = types.SimpleNamespace(Sack=Sack)
        sys.modules["dnf"] = dnf
        self.addCleanup(sys.modules.pop, "dnf")
        spec = importlib.util.spec_from_file_location("sal_ami", PLUGIN)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.SalAmi = module.SalAmi
        self.uid(0)

    def uid(self, uid):
        real, os.geteuid = os.geteuid, lambda: uid
        self.addCleanup(setattr, os, "geteuid", real)

    def plugin(self, releasever="2023.1"):
        conf = types.SimpleNamespace(cachedir=self.cache, releasever=releasever)
        return self.SalAmi(types.SimpleNamespace(conf=conf), None)

    def fill(self):
        os.makedirs(os.path.join(self.cache, "repo/packages"))
        for name in ("repo/packages/a.rpm", "repo.solv"):
            with open(os.path.join(self.cache, name), "w", encoding="utf-8") as f:
                f.write("x")
        os.symlink("/", os.path.join(self.cache, "link"))   # to be removed, not followed

    def test_no_file_lists(self):
        self.plugin().config()
        # As dnf calls it, and with everything else kept.
        self.assertEqual(self.Sack().load_repo("r", build_cache=True, load_filelists=True, load_presto=True), "loaded")
        self.assertEqual(self.calls, [("r", True, False, True)])

    def test_no_file_lists_for_other_users(self):
        self.uid(1000)
        self.plugin().config()
        self.Sack().load_repo("r", load_filelists=True)
        self.assertEqual(self.calls, [("r", False, False, False)])
        self.assertFalse(os.path.exists(self.cache))

    def test_another_dnf(self):
        """A dnf whose function has no such argument is called as dnf calls it."""
        self.Sack.load_repo = lambda sack, repo, build_cache=False: self.calls.append((repo, build_cache))
        self.plugin().config()
        self.Sack().load_repo("r", build_cache=True)
        self.assertEqual(self.calls, [("r", True)])

    def test_other_errors_are_dnfs(self):
        def load_repo(sack, repo, load_filelists=False):
            raise OSError("no space")
        self.Sack.load_repo = load_repo
        self.plugin().config()
        with self.assertRaises(OSError):
            self.Sack().load_repo("r")

    def test_empty_after_a_transaction(self):
        self.fill()
        self.plugin().transaction()
        self.assertEqual(os.listdir(self.cache), [])

    def test_no_cache(self):
        self.plugin().transaction()

    def test_empty_for_another_release(self):
        self.fill()
        self.plugin("2023.1").config()
        self.assertEqual(os.listdir(self.cache), ["releasever"])
        with open(os.path.join(self.cache, "repo.solv"), "w", encoding="utf-8"):
            pass
        self.plugin("2023.1").config()
        self.assertEqual(sorted(os.listdir(self.cache)), ["releasever", "repo.solv"])
        self.plugin("2023.2").config()
        self.assertEqual(os.listdir(self.cache), ["releasever"])


if __name__ == "__main__":
    unittest.main()
