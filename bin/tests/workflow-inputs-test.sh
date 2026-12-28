#!/usr/bin/env bash
# Self-test for bin/check-workflow-inputs.py (Workforce issue 678): an expression inside a run: script is refused in
# every form a workflow can write one (block, folded, inline, a plain scalar continued, a shell comment), a value passed
# through env: or with: is not, and the repository's own workflows pass. Hermetic: python3 only.
#   ./bin/tests/workflow-inputs-test.sh      exit 0 = all pass
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CHECK="$HERE/../check-workflow-inputs.py"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
PASS=0; FAILN=0
check() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAILN=$((FAILN+1)); printf 'FAIL: %s: expected [%s] got [%s]\n' "$1" "$3" "$2"; fi; }
verdict() { if python3 -I "$CHECK" "$1" >/dev/null; then echo ok; else echo refused; fi; }
case_of() { printf '%s\n' "$2" > "$WORK/$1.yml"; verdict "$WORK/$1.yml"; }

check "env: and with: carry the values" "$(case_of good 'jobs:
  a:
    steps:
      - uses: actions/checkout@v4
        with:
          ref: ${{ inputs.ref }}
      - name: Pin ${{ inputs.version }}
        env:
          VERSION: ${{ inputs.version }}
        run: |
          echo "$VERSION"
          docker buildx imagetools inspect x --format '"'"'{{json .Manifest}}'"'"'
        shell: bash
      - env:
          AFTER: ${{ github.event.inputs.x }}
        run: echo "$AFTER"')" ok
check "block script" "$(case_of block 'jobs:
  a:
    steps:
      - run: |
          sed -i "s/x/${{ inputs.version }}/" f')" refused
check "folded script" "$(case_of folded 'jobs:
  a:
    steps:
      - name: x
        run: >-
          echo
          ${{ github.event.pull_request.title }}')" refused
check "inline script" "$(case_of inline 'jobs:
  a:
    steps:
      - run: echo ${{ inputs.version }}')" refused
check "plain scalar continued" "$(case_of plain 'jobs:
  a:
    steps:
      - run: echo
          ${{ github.head_ref }}')" refused
check "a shell comment is expanded too" "$(case_of comment 'jobs:
  a:
    steps:
      - run: |
          # was ${{ inputs.version }}
          true')" refused
check "after a blank line in the script" "$(case_of blank 'jobs:
  a:
    steps:
      - run: |
          true

          echo ${{ steps.x.outputs.y }}')" refused
check "a trusted-looking context is refused too" "$(case_of owner 'jobs:
  a:
    steps:
      - run: OWNER="${{ github.repository_owner }}"')" refused
check "github-script's script:" "$(case_of ghscript 'jobs:
  a:
    steps:
      - uses: actions/github-script@v7
        with:
          script: console.log("${{ inputs.version }}")')" refused
check "a composite action's step" "$(case_of composite 'runs:
  using: composite
  steps:
    - shell: bash
      run: echo ${{ inputs.version }}')" refused
check "a one-line step" "$(case_of flow 'jobs:
  a:
    steps:
      - { name: x, run: "echo ${{ inputs.version }}" }')" refused
check "a quoted key" "$(case_of quoted 'jobs:
  a:
    steps:
      - "run": echo ${{ inputs.version }}')" refused
check "a space before the colon" "$(case_of spaced 'jobs:
  a:
    steps:
      - run : echo ${{ inputs.version }}')" refused
check "an explicit key" "$(case_of explicit 'jobs:
  a:
    steps:
      - ? run
        : echo ${{ inputs.version }}')" refused
check "an alias for the script" "$(case_of alias 'jobs:
  a:
    env:
      X: &s "echo hi"
    steps:
      - run: *s')" refused
check "CRLF line ends" "$(case_of crlf "$(printf 'jobs:\r\n  a:\r\n    steps:\r\n      - run: |\r\n          echo ${{ inputs.version }}\r\n')")" refused
check "the shell: command" "$(case_of shell 'jobs:
  a:
    steps:
      - shell: bash -c "echo ${{ inputs.version }}; bash {0}"
        run: true')" refused
check "defaults: run: holds settings" "$(case_of defaults 'jobs:
  a:
    defaults:
      run:
        shell: bash
        working-directory: ${{ inputs.dir }}
    steps:
      - run: echo ok')" ok
check "defaults: run: shell:" "$(case_of defshell 'jobs:
  a:
    defaults:
      run:
        shell: bash -c "${{ inputs.x }} {0}"
    steps:
      - run: echo ok')" refused
check "an explicit key ends at the next key" "$(case_of explicit2 'jobs:
  a:
    steps:
      - ? run
        : echo ok
        env:
          V: ${{ inputs.version }}')" ok
check "no workflow given" "$(python3 -I "$CHECK" >/dev/null 2>&1; echo $?)" 2
check "the repository's workflows" "$(python3 -I "$CHECK" "$HERE"/../../.github/workflows/*.yml >/dev/null && echo ok || echo refused)" ok

printf 'workflow-inputs-test: %d passed, %d failed\n' "$PASS" "$FAILN"
[ "$FAILN" -eq 0 ]
