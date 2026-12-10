# sal-ami

**Thinly sliced Linux images.**

**sal** stands for **S**ize-**A**ware **L**inux. sal-ami builds minimal-size AMIs for popular Linux distros, starting with Ubuntu.

The goal is the smallest image that is still a normal server: a 1 GiB root volume (the EBS minimum) with enough free space left for `apt upgrade` to work on a running instance. Image size is measured, budgeted and enforced in CI, so it cannot creep up unnoticed.

Images are built to a raw disk image with a plain root shell script (no Packer, no AWS credentials, runs locally). They are published to EC2 only after they have booted and passed smoke tests on a real instance.

See [doc/project_principles.md](doc/project_principles.md) for the design rules.
