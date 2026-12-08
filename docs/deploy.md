# AWS 배포 가이드 (도메인 없이, GitHub Actions 자동 배포)

```
사용자 ──https──▶ CloudFront (xxxx.cloudfront.net)
                    ├─ /api/*  ──http──▶ EC2 :80 (Docker, FastAPI) ──▶ Supabase / RunPod
                    └─ 그 외    ──────▶ S3 (React PWA)
```
- 프론트와 API가 같은 주소라서 도메인·인증서·CORS 설정이 필요 없습니다.
- `main`에 push 하면 바뀐 쪽만 자동 배포됩니다. 백엔드: 테스트 → 이미지를 ECR에 올림 → SSM으로 EC2에서 마이그레이션·재시작. 프론트: 테스트 → 빌드 → S3 → CloudFront 캐시 비움.
- 리전은 시드니(`ap-southeast-2`)를 씁니다. 무료 플랜 계정은 시드니 한 곳만 쓸 수 있습니다. (서울 등은 "리전 사용 불가"로 막힘) 아래 `<ACCOUNT_ID>`는 본인 AWS 계정 번호(12자리)로 바꾸세요.

## 0. 먼저 준비
- **DB**: 시연용(사용자 1~2명, 서버 1대)이라 **SQLite**를 씁니다. EC2의 `/opt/synap/data/synap.db` 파일에 저장되며 배포해도 유지됩니다. 실제 서비스로 전환할 때는 Supabase(Postgres)의 `DATABASE_URL`로 바꾸면 됩니다. (`postgresql+psycopg://USER:PASSWORD@HOST:5432/postgres` 형식)
- 무료 플랜은 리전이 시드니로 고정되어 지역 선택 메뉴가 보이지 않을 수 있습니다. 주소창에 `ap-southeast-2`가 있는지 확인하세요. 루트 계정 대신 IAM Identity Center/IAM 사용자로 작업하는 것을 권장합니다.
- 예산 알림: Billing → Budgets 에서 월 $30 알림을 걸어 두면 크레딧이 새는 것을 빨리 알 수 있습니다.

## 1. 저장소(ECR)와 S3 버킷 3개
| 무엇 | 만드는 곳 | 이름 예시 |
|---|---|---|
| 도커 이미지 저장소 | ECR → Create repository (Private) | `synap-api` |
| 프론트 파일 | S3 → Create bucket (**퍼블릭 차단 유지**) | `synap-frontend-<ACCOUNT_ID>` |
| 배포 파일 전달용 | S3 → Create bucket (퍼블릭 차단 유지) | `synap-deploy-<ACCOUNT_ID>` |

ECR 저장소에는 라이프사이클 규칙으로 "이미지 10개 초과분 삭제"를 걸어 두세요. (용량 절약)

## 2. EC2
1. **IAM 역할** (EC2용) 생성: 이름 `synap-ec2-role`, 정책 `AmazonSSMManagedInstanceCore`, `AmazonEC2ContainerRegistryReadOnly`, 그리고 아래 인라인 정책(배포 버킷 읽기).
   ```json
   {"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject"],"Resource":"arn:aws:s3:::synap-deploy-<ACCOUNT_ID>/*"}]}
   ```
2. **인스턴스 시작**: Amazon Linux 2023, `t3.small`, 스토리지 20GB, IAM 인스턴스 프로파일 `synap-ec2-role`. 키 페어는 없어도 됩니다(SSH 대신 SSM 사용).
3. **보안 그룹**: 인바운드는 **HTTP 80, 소스 = 접두사 목록 `com.amazonaws.global.cloudfront.origin-facing`** 하나만 둡니다. (CloudFront에서 오는 요청만 허용. 22번은 열지 않음)
4. **사용자 데이터**에 `deploy/ec2-bootstrap.sh` 내용을 붙여넣습니다. (또는 시작 후 SSM Session Manager로 접속해 실행)
5. **Elastic IP**를 할당해 인스턴스에 연결합니다. 재시작해도 주소가 바뀌지 않게 하는 용도입니다. 연결된 뒤 인스턴스 상세의 **퍼블릭 IPv4 DNS**(`ec2-…compute.amazonaws.com`)를 적어 둡니다. CloudFront 오리진에 필요합니다.
6. 인스턴스에 SSM Session Manager로 접속(EC2 콘솔 → Connect → Session Manager)해서 비밀 값을 넣습니다.
   ```bash
   sudo vi /opt/synap/.env
   ```
   `.env.example`을 참고해 최소 아래를 채웁니다. 이 파일은 서버에만 있고 GitHub에는 올리지 않습니다.
   ```
   DATABASE_URL=sqlite:////data/synap.db        # 슬래시 4개. 컨테이너 안 /data 가 EC2 의 /opt/synap/data
   JWT_SECRET=<긴 무작위 문자열>                 # openssl rand -hex 32
   CRISIS_LOG_SECRET=<긴 무작위 문자열>
   CORS_ORIGINS=https://<나중에 알게 될 cloudfront 주소>
   LLM_MODE=runpod
   RUNPOD_ENDPOINT_URL=https://api.runpod.ai/v2/<엔드포인트 ID>
   RUNPOD_API_KEY=...
   VAPID_PUBLIC_KEY=...
   VAPID_PRIVATE_KEY=...
   ```
   (`LLM_MODE=mock`으로 먼저 띄워 흐름만 확인해도 됩니다.)

## 3. CloudFront
Create distribution:
1. **오리진 1 (S3)**: 프론트 버킷, Origin access = **Origin access control(OAC)** 새로 생성. 생성 후 안내되는 버킷 정책을 버킷에 적용(Copy policy → 버킷 권한에 붙여넣기).
2. **Default root object**: `index.html`
3. **오리진 2 (EC2)**: Origin domain = 위에서 적어 둔 EC2 퍼블릭 DNS, Protocol = **HTTP only**, HTTP port 80. **Response timeout = 60초** 로 올립니다. (모델 첫 응답이 느릴 수 있음)
4. **동작(Behavior)** 두 개
   - 기본 `*` → S3 오리진, Viewer protocol = Redirect HTTP to HTTPS, 캐시 정책 `CachingOptimized`.
   - 경로 `/api/*` → EC2 오리진, 허용 메서드 **GET, HEAD, OPTIONS, PUT, POST, PATCH, DELETE**, 캐시 정책 **CachingDisabled**, 오리진 요청 정책 **AllViewerExceptHostHeader**.
5. **Error pages**: 403 → `/index.html` 200, 404 → `/index.html` 200 (SPA 새로고침용).
6. 만들어지면 **배포 도메인 이름**(`dxxxx.cloudfront.net`)이 서비스 주소입니다. 이 주소를 EC2의 `/opt/synap/.env` `CORS_ORIGINS`에 넣습니다. (같은 주소 호출이라 대개 필요 없지만 안전하게)

## 4. GitHub → AWS 연결 (OIDC, 액세스 키 없음)
1. IAM → Identity providers → Add provider → OpenID Connect, URL `https://token.actions.githubusercontent.com`, Audience `sts.amazonaws.com`.
2. IAM → Roles → Create role → Web identity → 위 공급자 선택, Audience `sts.amazonaws.com`, 이름 `synap-github-deploy`. 생성 후 **신뢰 정책**을 아래처럼 이 저장소의 `main`으로만 제한합니다.
   ```json
   {"Version":"2012-10-17","Statement":[{"Effect":"Allow",
     "Principal":{"Federated":"arn:aws:iam::<ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com"},
     "Action":"sts:AssumeRoleWithWebIdentity",
     "Condition":{"StringEquals":{"token.actions.githubusercontent.com:aud":"sts.amazonaws.com",
       "token.actions.githubusercontent.com:sub":"repo:jiyeagirl/cbt-chatbot:ref:refs/heads/main"}}}]}
   ```
3. 이 역할에 붙일 권한 정책(인라인):
   ```json
   {"Version":"2012-10-17","Statement":[
     {"Effect":"Allow","Action":"ecr:GetAuthorizationToken","Resource":"*"},
     {"Effect":"Allow","Action":["ecr:BatchCheckLayerAvailability","ecr:InitiateLayerUpload","ecr:UploadLayerPart","ecr:CompleteLayerUpload","ecr:PutImage"],
      "Resource":"arn:aws:ecr:ap-southeast-2:<ACCOUNT_ID>:repository/synap-api"},
     {"Effect":"Allow","Action":["s3:PutObject"],"Resource":"arn:aws:s3:::synap-deploy-<ACCOUNT_ID>/*"},
     {"Effect":"Allow","Action":["s3:PutObject","s3:DeleteObject","s3:GetObject"],"Resource":"arn:aws:s3:::synap-frontend-<ACCOUNT_ID>/*"},
     {"Effect":"Allow","Action":"s3:ListBucket","Resource":"arn:aws:s3:::synap-frontend-<ACCOUNT_ID>"},
     {"Effect":"Allow","Action":"cloudfront:CreateInvalidation","Resource":"arn:aws:cloudfront::<ACCOUNT_ID>:distribution/<DISTRIBUTION_ID>"},
     {"Effect":"Allow","Action":["ssm:SendCommand"],"Resource":[
        "arn:aws:ssm:ap-southeast-2::document/AWS-RunShellScript",
        "arn:aws:ec2:ap-southeast-2:<ACCOUNT_ID>:instance/<INSTANCE_ID>"]},
     {"Effect":"Allow","Action":["ssm:GetCommandInvocation","ssm:ListCommandInvocations"],"Resource":"*"}
   ]}
   ```
4. GitHub 저장소 → Settings → Secrets and variables → Actions.
   - **Secrets**: `AWS_ROLE_ARN` = 위 역할의 ARN
   - **Variables**:

     | 이름 | 값 |
     |---|---|
     | `AWS_REGION` | `ap-southeast-2` |
     | `ECR_REPOSITORY` | `synap-api` |
     | `DEPLOY_BUCKET` | `synap-deploy-<ACCOUNT_ID>` |
     | `EC2_INSTANCE_ID` | `i-0123...` |
     | `FRONTEND_BUCKET` | `synap-frontend-<ACCOUNT_ID>` |
     | `CLOUDFRONT_DISTRIBUTION_ID` | `E123...` |

## 5. 첫 배포
GitHub → Actions → **Deploy backend** → Run workflow, 이어서 **Deploy frontend** → Run workflow. 이후로는 `main`에 머지될 때마다 자동입니다.

확인:
```bash
curl https://<dxxxx>.cloudfront.net/api/v1/health     # {"status":"ok"}
```
브라우저로 `https://<dxxxx>.cloudfront.net` 을 열어 온보딩 → 대화까지 해 봅니다.

## 운영 메모
- **로그**: EC2에 Session Manager로 접속 → `cd /opt/synap && sudo docker compose logs -f api`
- **롤백**: Actions에서 이전 성공 실행을 Re-run 하면 그 커밋의 이미지로 되돌아갑니다. (DB 마이그레이션은 되돌아가지 않으니 주의)
- **보관 기간 정리**는 EC2의 cron(`/etc/cron.d/synap-retention`)이 매일 새벽 4시(KST)에 돌립니다.
- **웹 푸시**(상담 알림)는 HTTPS가 필요한데 CloudFront 주소가 HTTPS라서 그대로 동작합니다.
- **SQLite 주의**: EC2 인스턴스를 삭제하면 DB도 사라집니다. 시연 데이터를 남기려면 EBS 스냅샷을 만들어 두세요. 서버를 2대 이상으로 늘리거나 실제 이용자를 받을 때는 Supabase로 옮기세요.
- 서버를 한 대로 운영하므로 배포 중 몇 초는 끊깁니다. 이용자가 늘면 그때 로드밸런서·다중 서버를 검토하세요.
- 비용: EC2 t3.small ≈ $17/월, Elastic IP ≈ $3.6/월, 나머지는 소액입니다. RunPod 비용은 별도입니다.
