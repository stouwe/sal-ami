"""dnf plugin of sal-ami, installed as sal_ami.py: lets dnf work on an instance with 512 MiB of memory and a 1 GiB volume.

- It doesn't load the lists of all files in the repository. An upgrade takes 210 MiB of memory without them and 550 with them, and
  90 MiB less in the cache. The price: "dnf provides <path>" and "dnf repoquery -l" only know some paths, such as those in /usr/bin and
  /etc. This dnf has no setting for it, so the plugin wraps a function inside dnf.
- It empties the cache after each transaction, and when --releasever changes: dnf keeps what it had of another version.

If it fails, dnf goes on without it, but then needs more memory. Tested by tests/dnf-plugin-test.py and tests/guest-checks.sh.
"""
import os
import shutil

import dnf


class SalAmi(dnf.Plugin):
    name = "sal_ami"

    def _clean(self):
        cache = self.base.conf.cachedir
        for name in os.listdir(cache) if os.path.isdir(cache) else []:
            path = os.path.join(cache, name)
            if os.path.isdir(path) and not os.path.islink(path):
                shutil.rmtree(path, ignore_errors=True)
            else:
                os.unlink(path)

    def _clean_other_release(self):
        mark, now, before = os.path.join(self.base.conf.cachedir, "releasever"), self.base.conf.releasever or "", ""
        if os.path.exists(mark):
            with open(mark, encoding="utf-8") as f:
                before = f.read()
        if before != now:
            self._clean()
            os.makedirs(self.base.conf.cachedir, exist_ok=True)
            with open(mark, "w", encoding="utf-8") as f:
                f.write(now)

    def config(self):
        real = dnf.sack.Sack.load_repo

        def load_repo(sack, *args, **kwargs):
            try:
                return real(sack, *args, **{**kwargs, "load_filelists": False})
            except TypeError:   # another dnf than this was written for
                return real(sack, *args, **kwargs)
        dnf.sack.Sack.load_repo = load_repo
        if os.geteuid() == 0:   # other users have a cache of their own
            self._clean_other_release()

    def transaction(self):
        self._clean()
