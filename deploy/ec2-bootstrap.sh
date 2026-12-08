#!/usr/bin/env bash
# EC2(Amazon Linux 2023) 를 처음 만들 때 한 번만 실행한다. (인스턴스 생성 화면의 "사용자 데이터"에 붙여넣어도 됨)
set -euo pipefail

dnf install -y docker cronie
systemctl enable --now docker crond

# docker compose 플러그인
mkdir -p /usr/local/lib/docker/cli-plugins
curl -fsSL "https://github.com/docker/compose/releases/download/v2.29.7/docker-compose-linux-x86_64" \
  -o /usr/local/lib/docker/cli-plugins/docker-compose
chmod +x /usr/local/lib/docker/cli-plugins/docker-compose

mkdir -p /opt/synap /opt/synap/data
chown 1000:1000 /opt/synap/data   # 컨테이너의 app 사용자(uid 1000)가 SQLite 파일을 쓴다
touch /opt/synap/.env
chmod 600 /opt/synap/.env

# 보관 기간이 지난 기록 정리: 매일 UTC 19:00 (= 한국 새벽 4시)
cat > /etc/cron.d/synap-retention <<'CRON'
0 19 * * * root cd /opt/synap && . ./.image && export API_IMAGE && docker compose run --rm api python -m app.services.retention >> /var/log/synap-retention.log 2>&1
CRON
