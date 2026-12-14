#!/usr/bin/env bash
set -euo pipefail

source_dir="$(cd "$(dirname "$0")" && pwd)"
worker_dir=/opt/soccershots-batch-worker
service_name=soccershots-s3-worker.service
config_file=/etc/soccershots-s3-worker.env

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Run this installer with sudo." >&2
  exit 1
fi
if systemctl is-active --quiet "$service_name"; then
  echo "The SoccerShots worker is already active; refusing to interrupt a batch." >&2
  exit 1
fi
id ai-service >/dev/null
getent group ai-jobs >/dev/null
if [[ ! -r "$config_file" ]]; then
  echo "Create $config_file from the example and fill it in locally before installing." >&2
  exit 1
fi
chown root:ai-jobs "$config_file"
chmod 0640 "$config_file"
scratch_dir=""
while IFS='=' read -r key value; do
  if [[ "$key" == "SOCCERSHOTS_SCRATCH" ]]; then
    scratch_dir="$value"
    break
  fi
done < "$config_file"
if [[ "$scratch_dir" != /mnt/ai-scratch/* ]]; then
  echo "Set SOCCERSHOTS_SCRATCH to a directory under the temporary NVMe mount in $config_file." >&2
  exit 1
fi
test -x /usr/bin/python3
command -v aws >/dev/null
test -d /mnt/ai-scratch

install -d -o root -g root -m 0755 "$worker_dir"
install -o root -g root -m 0644 "$source_dir/soccershots_s3_worker.py" "$worker_dir/soccershots_s3_worker.py"
install -o root -g root -m 0644 "$source_dir/soccershots-s3-worker.service" "/etc/systemd/system/$service_name"
install -d -o ai-service -g ai-jobs -m 0750 "$scratch_dir"
systemctl daemon-reload
systemctl enable --now "$service_name"
systemctl is-active --quiet "$service_name"
echo "SoccerShots S3 worker is active. No existing service, model, prompt, or AI Video Director file was changed."
