#!/usr/bin/env bash
set -euo pipefail

retry() {
  local attempt
  for attempt in {1..8}; do
    if "$@"; then
      return 0
    fi
    sleep "$((attempt * 5))"
  done
  return 1
}

retry dnf install -y docker awscli-2 unzip
systemctl enable --now docker

compose_version=v2.40.3
compose_file=docker-compose-linux-x86_64
compose_assets="https://github.com/docker/compose/releases/download/$compose_version"
compose_tmp=$(mktemp -d)
trap 'rm -f "$compose_tmp/$compose_file" "$compose_tmp/$compose_file.sha256"; rmdir "$compose_tmp"' EXIT
retry curl --fail --silent --show-error --location "$compose_assets/$compose_file" --output "$compose_tmp/$compose_file"
retry curl --fail --silent --show-error --location "$compose_assets/$compose_file.sha256" --output "$compose_tmp/$compose_file.sha256"
compose_sha256=$(awk 'NR == 1 {print $1}' "$compose_tmp/$compose_file.sha256")
(
  cd "$compose_tmp"
  printf '%s  %s\n' "$compose_sha256" "$compose_file" | sha256sum --check
)
install -D -m 0755 "$compose_tmp/$compose_file" /usr/local/lib/docker/cli-plugins/docker-compose

umask 077
install -d -m 0700 /opt/student-archive
cd /opt/student-archive
export AWS_DEFAULT_REGION=eu-central-1
export AWS_PAGER=''
retry aws s3 cp --only-show-errors 's3://${bucket}/${app_key}' application.zip
printf '%s  %s\n' '${app_sha256}' application.zip | sha256sum --check
unzip -oq application.zip
rm -f application.zip

cookie_secret=$(retry aws secretsmanager get-secret-value \
  --secret-id '${streamlit_secret_arn}' --query SecretString --output text)
cat > .env <<ENV
AWS_DEFAULT_REGION=eu-central-1
S3_BUCKET=${bucket}
DB_HOST=${db_host}
DB_PORT=${db_port}
DB_NAME=${db_name}
DB_USER=${db_user}
DB_SSLMODE=require
DB_SECRET_ARN=${db_secret_arn}
APP_BIND_ADDRESS=0.0.0.0
STREAMLIT_BROWSER_SERVER_ADDRESS=${alb_dns}
STREAMLIT_BROWSER_SERVER_PORT=80
STREAMLIT_SERVER_COOKIE_SECRET=$cookie_secret
AWS_PDF_WORKER_ENABLED=true
ENV
unset cookie_secret

retry docker compose up -d --build --wait --wait-timeout 180
