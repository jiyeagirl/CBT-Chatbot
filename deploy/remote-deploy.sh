#!/usr/bin/env bash
# EC2 에서 실행된다. (GitHub Actions 가 SSM 으로 호출) 사용법: remote-deploy.sh <이미지 주소>
set -euo pipefail

IMAGE="$1"
REGION="${AWS_REGION:-ap-southeast-2}"
cd /opt/synap

aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "${IMAGE%%/*}"

export API_IMAGE="$IMAGE"
docker compose pull api
docker compose run --rm api alembic upgrade head   # 앱은 테이블을 만들지 않는다
docker compose up -d api
docker image prune -f

# 새 컨테이너가 살아났는지 확인 (최대 60초)
for i in $(seq 1 30); do
  if curl -fsS http://127.0.0.1/api/v1/health >/dev/null; then
    echo "배포 완료: $IMAGE"
    echo "API_IMAGE=$IMAGE" > /opt/synap/.image   # 정리 작업(cron)이 쓴다
    exit 0
  fi
  sleep 2
done
echo "헬스체크 실패" >&2
docker compose logs --tail 50 api >&2
exit 1
