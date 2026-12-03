#!/usr/bin/env bash
# Manually initiated Savvato static website deployment.
# Use: ./deploy-prod.sh [--dry-run]
set -euo pipefail
umask 077

repo="${SAVVATO_WEBSITE_ROOT:-$HOME/src/savvato-website}"
remote='haxwell_savvato@ssh.nyc1.nearlyfreespeech.net'
webroot='/home/public'
base_url='https://www.savvato.com'
backup_root='/home/private/savvato-deploy-backups'
stamp="$(date -u +%Y%m%dT%H%M%SZ)-$$"
backup="$backup_root/$stamp"
dry_run=0
case "${1:-}" in
  '') ;;
  --dry-run) dry_run=1 ;;
  -h|--help) printf 'Usage: %s [--dry-run]\n' "$0"; exit 0 ;;
  *) printf 'Usage: %s [--dry-run]\n' "$0" >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || { echo 'Too many arguments.' >&2; exit 2; }

# Explicit public release manifest. Add future public pages/assets here.
# Deliberately excludes legacy/privacy/account-deletion files, .git, ZIPs,
# configuration, and this deployment script. No remote deletions.
files=(
  assets/mock-interviews.jpg
  assets/mock-programming-job.jpg
  assets/savvato-icon.webp
  assets/savvato-official-logo.webp
  assets/site.css
  assets/tribe-official-logo.webp
  about.html
  development.html
  mock-interview.html
  mock-job.html
  tribe-app.html
  tribe-support.html
  index.html
)

for command in git rsync ssh curl sha256sum install mktemp; do
  command -v "$command" >/dev/null || {
    echo "STOP: Required local command missing: $command" >&2; exit 1;
  }
done
cd "$repo"
[[ $(git rev-parse --show-toplevel) == "$(pwd -P)" ]] || {
  echo 'STOP: Not at the expected Git repository root.' >&2; exit 1;
}

# Freeze the exact working-tree bytes reviewed locally, including staged edits.
# Do not publish untracked or symlinked files.
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/site"
for file in "${files[@]}"; do
  git ls-files --error-unmatch -- "$file" >/dev/null 2>&1 || {
    echo "STOP: Not tracked in Git: $file" >&2; exit 1;
  }
  [[ -f "$file" && ! -L "$file" ]] || {
    echo "STOP: Missing file or symbolic link: $file" >&2; exit 1;
  }
  [[ "$file" != assets/* || ! -L assets ]] || {
    echo 'STOP: assets is a symbolic link.' >&2; exit 1;
  }
  install -D -m 0644 -- "$file" "$work/site/$file"
done
printf '%s\n' "${files[@]}" > "$work/files.txt"

printf 'Savvato website deployment\nSource: %s\nBranch: %s\nCommit: %s\nDestination: %s:%s\n\n' \
  "$repo" "$(git branch --show-current)" "$(git rev-parse --short HEAD)" "$remote" "$webroot"
echo 'Publishing current working-tree bytes for these tracked website files:'
printf '  %s\n' "${files[@]}"

# Require the expected existing public and private directories. Remote shell
# setup is part of the same SSH connection as rsync; no password is stored.
remote_setup="test -d '$webroot' && test -d '$webroot/assets' && test ! -L '$webroot/assets' && test -d '/home/private' && test -w '/home/private'"
args=(
  --recursive --checksum --perms --chmod=F644,D755
  --no-implied-dirs --delay-updates --itemize-changes --stats
  --files-from="$work/files.txt"
  --backup --backup-dir="$backup"
  -e 'ssh -p 22 -o ConnectTimeout=15 -o ForwardAgent=no'
)
if (( dry_run )); then
  echo 'DRY RUN: no production files or backup directories will be changed.'
  args+=(--dry-run)
else
  printf 'Existing files that change will be backed up to %s\n' "$backup"
  remote_setup+=" && umask 077 && mkdir -p '$backup_root' && chmod 700 '$backup_root' && mkdir '$backup' && chmod 700 '$backup'"
fi
# Use POSIX sh explicitly for compatibility with the remote login shell.
# All embedded paths are fixed or derived from a numeric timestamp.
remote_command="sh -c '$(printf '%s' "$remote_setup && exec rsync \"\$@\"" | sed "s/'/'\\\\''/g")' sh"

if ! rsync "${args[@]}" --rsync-path="$remote_command" \
  "$work/site/" "$remote:$webroot/"; then
  echo 'STOP: rsync failed. Production may be partially updated; inspect before retrying.' >&2
  printf 'Backup location (if created): %s\n' "$backup" >&2
  exit 1
fi
(( dry_run == 0 )) || { echo 'Dry run complete. No files deployed.'; exit 0; }

# Check what the public site actually serves against the frozen local bytes.
# Cache-busting query string avoids verifying a stale browser/cache response.
echo
echo '=== Verify production HTTPS content ==='
failed=0
for file in "${files[@]}" /; do
  local_file="$file"
  url_path="$file"
  if [[ "$file" == / ]]; then local_file=index.html; url_path=''; fi
  expected=$(sha256sum "$work/site/$local_file"); expected=${expected%% *}
  if curl -fsSL --compressed --connect-timeout 10 --max-time 30 \
      -H 'Cache-Control: no-cache' \
      "$base_url/$url_path?deploy=$stamp" -o "$work/live"; then
    actual=$(sha256sum "$work/live"); actual=${actual%% *}
    if [[ "$actual" == "$expected" ]]; then
      printf '[OK] %s\n' "$file"
      continue
    fi
    printf '[FAIL] %s: served bytes differ\n' "$file" >&2
  else
    printf '[FAIL] %s: HTTPS request failed\n' "$file" >&2
  fi
  failed=1
done
if (( failed )); then
  printf '\nSTOP: Upload completed but public verification failed. Inspect before retrying.\nBackups: %s\n' "$backup" >&2
  exit 1
fi
printf '\nDeployment successful: %s/\nAll 13 release files and the homepage URL verified.\nBackups of overwritten files: %s\n' "$base_url" "$backup"
