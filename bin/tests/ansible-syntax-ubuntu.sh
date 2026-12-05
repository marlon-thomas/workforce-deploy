#!/usr/bin/env bash
# The playbook must load on the Ansible a first install really uses: install.sh installs Ubuntu's own
# ansible-core (2.16 on Ubuntu 24.04). That version reads a free-form shell task's text, comments
# included, for balanced quotes and Jinja blocks, so one apostrophe in a comment stopped every first
# install (Workforce issue 548). Updates and the appliance controller never run this playbook, so
# nothing else would notice.
#
# Runs ansible-playbook --syntax-check on site.yml in a pinned Ubuntu 24.04 container with apt's
# ansible-core, installed as install.sh installs it. Needs docker; the repository is mounted read-only.
set -euo pipefail
cd "$(dirname "$0")/../.."
IMAGE="ubuntu:24.04@sha256:fe81560990fae86dc4743202b2cb4d3df98d0bcf949173cecef15ce1127ef852"
docker run --rm -v "$PWD:/w:ro" "$IMAGE" bash -c '
  set -euo pipefail
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null
  # Exactly as install.sh does it: with its recommends, which bring the Ubuntu ansible package and the
  # collections the playbook uses.
  apt-get install -y -qq ansible-core >/dev/null
  ansible --version | head -1
  cp -r /w/ansible /tmp/a
  cd /tmp/a
  ansible-playbook -i localhost, --syntax-check site.yml
'
echo "ok   ansible/site.yml loads on Ubuntu 24.04's ansible-core"
