#!/usr/bin/env bash
# =============================================================================
# OpenMAIC 一键部署脚本：把本服务部署到远端服务器（SSH + Docker Compose）
# =============================================================================
# 在本机仓库根目录执行：
#   scripts/deploy-remote.sh                  # 构建镜像（按远端架构）并部署
#   scripts/deploy-remote.sh --no-build       # 跳过构建，直接用服务器上已有镜像
#   scripts/deploy-remote.sh --port 3200      # 改对外端口（默认 3100）
#   scripts/deploy-remote.sh --host user@host   # 改目标主机
#   scripts/deploy-remote.sh --dir /path      # 改远端目录
#   scripts/deploy-remote.sh --logs           # 跟随远端日志
#   scripts/deploy-remote.sh --down           # 停止远端服务（保留数据卷）
#   scripts/deploy-remote.sh --dry-run        # 只打印步骤，不做任何改动
#
# 远端要求：Linux + Docker（含 docker compose 插件）、免密 SSH；
# 若远端 docker 需要 sudo，则要求 sudo 免密（脚本会自动探测）。
#
# 首次部署会生成远端 .env.local（随机 ACCESS_CODE、OPENMAIC_SECRET_KEY，并从本机
# .env.local 或 ../litellm/.env 读取 LITELLM_MASTER_KEY）和远端 .env（随机数据库密码）。
# 之后再次部署会保留这些值；本机的 openmaic.yml 会同步到远端（LiteLLM 地址改写为
# host.docker.internal:4000，容器经 host-gateway 访问宿主机的 LiteLLM 网关）。
# =============================================================================
set -euo pipefail

REMOTE_HOST="${REMOTE_HOST:-ubuntu@101.43.233.182}"
REMOTE_DIR="${REMOTE_DIR:-/home/ubuntu/openmaic}"
OPENMAIC_PORT="${OPENMAIC_PORT:-3100}"
SSH_PORT="${SSH_PORT:-22}"
PLATFORM="${PLATFORM:-}"            # 空：按远端 uname -m 自动判断
APP_MEM_LIMIT="${OPENMAIC_MEM_LIMIT:-2g}"
PG_MEM_LIMIT="${POSTGRES_MEM_LIMIT:-512m}"
DRY_RUN=false
NO_BUILD=false
MODE=deploy                         # deploy | logs | down

BLUE=$'\033[0;34m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; RED=$'\033[0;31m'; BOLD=$'\033[1m'; NC=$'\033[0m'
if [ ! -t 1 ]; then BLUE=''; GREEN=''; YELLOW=''; RED=''; BOLD=''; NC=''; fi
info() { printf '%s[信息]%s %s\n' "$BLUE" "$NC" "$*"; }
ok()   { printf '%s[完成]%s %s\n' "$GREEN" "$NC" "$*"; }
warn() { printf '%s[注意]%s %s\n' "$YELLOW" "$NC" "$*"; }
die()  { printf '%s[错误]%s %s\n' "$RED" "$NC" "$*" >&2; exit 1; }
step() { printf '\n%s%s>> %s%s\n' "$BOLD" "$BLUE" "$*" "$NC"; }

usage() {
  sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    --host)     REMOTE_HOST="$2"; shift 2 ;;
    --dir)      REMOTE_DIR="$2"; shift 2 ;;
    --port)     OPENMAIC_PORT="$2"; shift 2 ;;
    --ssh-port) SSH_PORT="$2"; shift 2 ;;
    --platform) PLATFORM="$2"; shift 2 ;;
    --no-build) NO_BUILD=true; shift ;;
    --logs)     MODE=logs; shift ;;
    --down)     MODE=down; shift ;;
    --dry-run)  DRY_RUN=true; shift ;;
    -h|--help)  usage ;;
    *)          printf '未知参数: %s\n' "$1" >&2; usage ;;
  esac
done

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"

TMP_DOCKERFILE=""; TMP_LOCAL=""; TMP_ENV=""; TMP_YML=""; TMP_OVERRIDE=""
cleanup() { rm -f "$TMP_DOCKERFILE" "$TMP_LOCAL" "$TMP_ENV" "$TMP_YML" "$TMP_OVERRIDE"; }
trap cleanup EXIT

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10 -p "$SSH_PORT")
rsh() { ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "$@"; }

# ---- 0. 本机检查 -------------------------------------------------------------
command -v ssh >/dev/null 2>&1 || die "本机缺少 ssh"
command -v gzip >/dev/null 2>&1 || die "本机缺少 gzip"
command -v python3 >/dev/null 2>&1 || die "本机缺少 python3（用于生成构建用的 Dockerfile）"
command -v openssl >/dev/null 2>&1 || die "本机缺少 openssl（用于生成随机密钥）"
# 随机字母数字串（openssl 输出有限，避免 pipefail 下 head 提前关闭管道触发 SIGPIPE）
rand_alnum() { openssl rand -base64 64 | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c1-"$1"; }
if command -v podman >/dev/null 2>&1; then ENGINE=podman
elif command -v docker >/dev/null 2>&1; then ENGINE=docker
else die "本机缺少 podman 或 docker"; fi
[ -f Dockerfile ] || die "请在 OpenMAIC 仓库根目录运行（找不到 Dockerfile）"
[ -f docker-compose.yml ] || die "找不到 docker-compose.yml"

info "目标服务器 ${BOLD}${REMOTE_HOST}${NC}"
if ! rsh true 2>/dev/null; then
  die "无法免密登录 ${REMOTE_HOST}（请先配置 ssh 公钥，例如 ssh-copy-id ${REMOTE_HOST}）"
fi
ok "SSH 连接正常"

# ---- 1. 远端 Docker 探测 -----------------------------------------------------
DOCKER=""
if rsh "docker info >/dev/null 2>&1"; then DOCKER="docker"
elif rsh "sudo -n docker info >/dev/null 2>&1"; then DOCKER="sudo docker"
else die "远端没有可用的 Docker，或 sudo 需要密码（无法免密执行）"; fi
rsh "$DOCKER compose version >/dev/null 2>&1" || die "远端缺少 docker compose 插件"
info "远端 Docker：$DOCKER"

# ---- 2. 远端架构 → 构建平台 --------------------------------------------------
REMOTE_ARCH="$(rsh 'uname -m' | tr -d '\r')"
case "$REMOTE_ARCH" in
  x86_64|amd64)  AUTO_PLATFORM="linux/amd64" ;;
  aarch64|arm64) AUTO_PLATFORM="linux/arm64" ;;
  *) die "不支持的远端架构：$REMOTE_ARCH" ;;
esac
PLATFORM="${PLATFORM:-$AUTO_PLATFORM}"
# 本地构建标签按平台区分：不覆盖本机 docker compose 部署用的 openmaic-openmaic:latest。
PLATFORM_TAG="deploy-$(printf '%s' "$PLATFORM" | tr '/.' '--')"
info "远端架构 ${REMOTE_ARCH} → 镜像平台 ${PLATFORM}（标签 openmaic-openmaic:${PLATFORM_TAG}）"

# ---- 3. 快捷模式 -------------------------------------------------------------
if [ "$MODE" = logs ]; then
  exec ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "cd '$REMOTE_DIR' && $DOCKER compose logs -f --tail=100"
fi
if [ "$MODE" = down ]; then
  info "停止远端服务（保留数据卷）"
  rsh "cd '$REMOTE_DIR' && $DOCKER compose down"
  ok "已停止"
  exit 0
fi

# ---- 4. 端口检查 -------------------------------------------------------------
if rsh "ss -ltn 2>/dev/null | grep -qE '[:.]${OPENMAIC_PORT}[[:space:]]'"; then
  # 端口被占用：如果是本项目自己的 openmaic 容器（重复部署），允许继续并重建。
  PORT_OWNER="$(rsh "$DOCKER ps --format '{{.Names}} {{.Ports}}' 2>/dev/null | grep -E ':${OPENMAIC_PORT}->' | head -1" || true)"
  case "$PORT_OWNER" in
    openmaic-openmaic-1*|openmaic_openmaic_1*)
      info "端口 ${OPENMAIC_PORT} 由现有 openmaic 容器占用，将重建该容器" ;;
    *)
      die "远端端口 ${OPENMAIC_PORT} 已被占用${PORT_OWNER:+（${PORT_OWNER}）}，请用 --port 指定其他端口" ;;
  esac
fi

# ---- 5. 远端目录与配置文件 ---------------------------------------------------
step "准备远端目录与配置（${REMOTE_DIR}）"
if $DRY_RUN; then echo "[dry-run] mkdir -p '$REMOTE_DIR'"; else rsh "mkdir -p '$REMOTE_DIR'"; fi

# 5a. Compose 级 .env（用于 compose 插值；首次生成随机数据库密码）
if ! rsh "test -f '$REMOTE_DIR/.env'"; then
  PG_PASS="$(rand_alnum 24)"
  TMP_ENV="$(mktemp)"
  cat > "$TMP_ENV" <<EOF
# 由 scripts/deploy-remote.sh 生成：compose 插值变量（应用本身不读）
PERSISTENCE_POSTGRES_PASSWORD=${PG_PASS}
OPENMAIC_PUBLISH_ADDRESS=0.0.0.0
OPENMAIC_PORT=${OPENMAIC_PORT}
EOF
  if $DRY_RUN; then
    echo "[dry-run] 写入远端 .env（随机 PERSISTENCE_POSTGRES_PASSWORD，OPENMAIC_PORT=${OPENMAIC_PORT}）"
  else
    ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "umask 077 && cat > '$REMOTE_DIR/.env'" < "$TMP_ENV"
  fi
  ok "已生成远端 .env"
else
  if $DRY_RUN; then
    echo "[dry-run] 更新远端 .env 的 OPENMAIC_PORT=${OPENMAIC_PORT} / OPENMAIC_PUBLISH_ADDRESS=0.0.0.0"
  else
    rsh "sed -i 's/^OPENMAIC_PORT=.*/OPENMAIC_PORT=${OPENMAIC_PORT}/' '$REMOTE_DIR/.env'; \
         grep -q '^OPENMAIC_PORT=' '$REMOTE_DIR/.env' || echo 'OPENMAIC_PORT=${OPENMAIC_PORT}' >> '$REMOTE_DIR/.env'; \
         grep -q '^OPENMAIC_PUBLISH_ADDRESS=' '$REMOTE_DIR/.env' || echo 'OPENMAIC_PUBLISH_ADDRESS=0.0.0.0' >> '$REMOTE_DIR/.env'"
  fi
  ok "沿用远端已有 .env"
fi

# 5b. 远端 .env.local（应用配置；首次生成 ACCESS_CODE / OPENMAIC_SECRET_KEY）
if ! rsh "test -f '$REMOTE_DIR/.env.local'"; then
  LITELLM_KEY="$(sed -n 's/^LITELLM_MASTER_KEY=//p' .env.local 2>/dev/null | tail -1 | tr -d '\r')"
  if [ -z "$LITELLM_KEY" ] && [ -f ../litellm/.env ]; then
    LITELLM_KEY="$(sed -n 's/^LITELLM_MASTER_KEY=//p' ../litellm/.env | tail -1 | tr -d '\r')"
  fi
  [ -n "$LITELLM_KEY" ] || warn "本机 .env.local 与 ../litellm/.env 都没有 LITELLM_MASTER_KEY，远端需自行补上"
  SECRET_KEY="$(rand_alnum 64)"
  ACCESS_CODE="$(rand_alnum 24)"
  TMP_LOCAL="$(mktemp)"
  cat > "$TMP_LOCAL" <<EOF
# 由 scripts/deploy-remote.sh 生成：OpenMAIC 远端运行配置（含密钥，勿提交）
LITELLM_MASTER_KEY=${LITELLM_KEY}
OPENMAIC_SECRET_KEY=${SECRET_KEY}
ACCESS_CODE=${ACCESS_CODE}
# 服务器通过明文 HTTP 对外，Secure cookie 会被浏览器丢弃
COOKIE_SECURE=0
EOF
  if $DRY_RUN; then
    echo "[dry-run] 写入远端 .env.local（LITELLM_MASTER_KEY + 随机 OPENMAIC_SECRET_KEY / ACCESS_CODE）"
  else
    ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "umask 077 && cat > '$REMOTE_DIR/.env.local'" < "$TMP_LOCAL"
  fi
  ok "已生成远端 .env.local"
else
  ok "沿用远端已有 .env.local（ACCESS_CODE 等保持不变）"
fi

# 5c. openmaic.yml：同步本机模型配置，LiteLLM 地址改写为宿主机网关
HAS_YML=false
if [ -f openmaic.yml ]; then
  HAS_YML=true
  TMP_YML="$(mktemp)"
  sed -E 's#(baseUrl:[[:space:]]*)https?://[^/]+:4000/v1#\1http://host.docker.internal:4000/v1#g' openmaic.yml > "$TMP_YML"
  if $DRY_RUN; then
    echo "[dry-run] 上传 openmaic.yml（baseUrl → http://host.docker.internal:4000/v1）"
  else
    ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "cat > '$REMOTE_DIR/openmaic.yml'" < "$TMP_YML"
  fi
  ok "已同步 openmaic.yml"
else
  warn "本地没有 openmaic.yml，跳过模型配置同步（远端没有它就无法生成课程）"
fi

# 5d. Compose 文件与远端 override
TMP_OVERRIDE="$(mktemp)"
{
  cat <<EOF
# 由 scripts/deploy-remote.sh 生成：远端部署覆盖项
services:
  openmaic:
    image: openmaic-openmaic:${PLATFORM_TAG}
    extra_hosts:
      - "host.docker.internal:host-gateway"
    mem_limit: ${APP_MEM_LIMIT}
EOF
  if $HAS_YML; then
    cat <<'EOF'
    volumes:
      - ./openmaic.yml:/app/openmaic.yml:ro
EOF
  fi
  cat <<EOF
  postgres:
    mem_limit: ${PG_MEM_LIMIT}
EOF
} > "$TMP_OVERRIDE"

if $DRY_RUN; then
  echo "[dry-run] 上传 docker-compose.yml、docker-compose.defaults.env、docker-compose.override.yml"
else
  ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "cat > '$REMOTE_DIR/docker-compose.yml'" < docker-compose.yml
  ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "cat > '$REMOTE_DIR/docker-compose.defaults.env'" < docker-compose.defaults.env
  ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "cat > '$REMOTE_DIR/docker-compose.override.yml'" < "$TMP_OVERRIDE"
fi
ok "已同步 Compose 配置"

# ---- 6. 构建并推送镜像 -------------------------------------------------------
if ! $NO_BUILD; then
  step "构建镜像（${PLATFORM}）"
  TMP_DOCKERFILE="$(mktemp)"
  python3 - "$TMP_DOCKERFILE" "$PLATFORM" <<'PY'
import re
import sys

out, platform = sys.argv[1], sys.argv[2]
src = open('Dockerfile').read()

# `next build` 的 TypeScript 检查在默认堆下会 OOM：仅构建阶段抬高 Node 堆。
old = 'RUN pnpm build\n'
new = 'ENV NODE_OPTIONS="--max-old-space-size=6144"\nRUN pnpm build\nENV NODE_OPTIONS=\n'
if old in src:
    src = src.replace(old, new, 1)

# pnpm store 缓存按平台隔离：另一架构填充的 store 缺少本架构的原生可选包
# （例如 @rollup/rollup-linux-x64-gnu）。
tag = re.sub(r'[^a-z0-9]+', '-', platform.lower()).strip('-')
src = src.replace('id=pnpm-store,', 'id=pnpm-store-%s,' % tag)
open(out, 'w').write(src)
PY
  if $DRY_RUN; then
    echo "[dry-run] $ENGINE build --platform $PLATFORM --build-arg NPM_REGISTRY= -f <生成构建用 Dockerfile> -t openmaic-openmaic:${PLATFORM_TAG} ."
    echo "[dry-run] 保存镜像并推送到服务器：$ENGINE save openmaic-openmaic:${PLATFORM_TAG} | gzip | ssh ... '$DOCKER load'"
  else
    # 显式传空的 NPM_REGISTRY：Buildah 会把上一阶段 ARG 的默认文本 `""`（两个字面
    # 引号）原样继承到下一阶段，导致 pnpm 写入非法的 registry 配置。
    if [ "$ENGINE" = podman ]; then
      podman build --platform "$PLATFORM" --build-arg "NPM_REGISTRY=${NPM_REGISTRY:-}" \
        -f "$TMP_DOCKERFILE" -t "openmaic-openmaic:${PLATFORM_TAG}" .
    else
      docker build --platform "$PLATFORM" --build-arg "NPM_REGISTRY=${NPM_REGISTRY:-}" \
        -f "$TMP_DOCKERFILE" -t "openmaic-openmaic:${PLATFORM_TAG}" .
    fi
    step "推送镜像到服务器"
    if [ "$ENGINE" = podman ]; then
      podman save --format docker-archive "openmaic-openmaic:${PLATFORM_TAG}" | gzip -1 | ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "$DOCKER load"
    else
      docker save "openmaic-openmaic:${PLATFORM_TAG}" | gzip -1 | ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "$DOCKER load"
    fi
    # Podman 保存的本地镜像带 localhost/ 前缀（docker load 后名字也是
    # localhost/openmaic-openmaic:...）；统一成 compose 使用的名字。
    rsh "$DOCKER tag 'localhost/openmaic-openmaic:${PLATFORM_TAG}' 'openmaic-openmaic:${PLATFORM_TAG}' >/dev/null 2>&1 || true"
  fi
  ok "镜像已就绪"
fi

# ---- 7. 启动远端服务 ---------------------------------------------------------
step "启动远端服务"
if $DRY_RUN; then
  echo "[dry-run] 确认远端镜像 openmaic-openmaic:${PLATFORM_TAG} 存在（必要时从 localhost/ 前缀 tag）"
  echo "[dry-run] cd '$REMOTE_DIR' && $DOCKER compose up -d --no-build --remove-orphans"
else
  if ! rsh "$DOCKER image inspect 'openmaic-openmaic:${PLATFORM_TAG}' >/dev/null 2>&1"; then
    if rsh "$DOCKER image inspect 'localhost/openmaic-openmaic:${PLATFORM_TAG}' >/dev/null 2>&1"; then
      rsh "$DOCKER tag 'localhost/openmaic-openmaic:${PLATFORM_TAG}' 'openmaic-openmaic:${PLATFORM_TAG}'"
    else
      die "远端缺少镜像 openmaic-openmaic:${PLATFORM_TAG}；请去掉 --no-build 重新运行以构建并推送"
    fi
  fi
  rsh "cd '$REMOTE_DIR' && $DOCKER compose up -d --no-build --remove-orphans"
fi

# ---- 8. 健康检查 -------------------------------------------------------------
step "健康检查"
if rsh "command -v curl >/dev/null 2>&1"; then FETCH="curl -fsS -m 5"; else FETCH="wget -qO- -T 5"; fi
HEALTH=""
if $DRY_RUN; then
  echo "[dry-run] 轮询 http://127.0.0.1:${OPENMAIC_PORT}/api/health"
else
  for _ in $(seq 1 60); do
    HEALTH="$(rsh "$FETCH http://127.0.0.1:${OPENMAIC_PORT}/api/health 2>/dev/null" || true)"
    [ -n "$HEALTH" ] && break
    sleep 2
  done
  if [ -z "$HEALTH" ]; then
    rsh "cd '$REMOTE_DIR' && $DOCKER compose logs --tail=40" || true
    die "健康检查失败：http://127.0.0.1:${OPENMAIC_PORT}/api/health 无响应"
  fi
  ok "健康检查通过：$HEALTH"
fi

# ---- 9. 汇总 -----------------------------------------------------------------
HOST_ONLY="${REMOTE_HOST#*@}"
ACCESS_CODE="$(rsh "sed -n 's/^ACCESS_CODE=//p' '$REMOTE_DIR/.env.local' 2>/dev/null | tail -1 | tr -d '\r'" || true)"
echo
ok "部署完成"
echo "  访问地址: http://${HOST_ONLY}:${OPENMAIC_PORT}"
if [ -n "$ACCESS_CODE" ]; then
  echo "  访问口令: ${ACCESS_CODE}"
fi
echo "  远端目录: ${REMOTE_DIR}"
echo "  查看日志: $0 --logs"
echo "  停止服务: $0 --down"
echo
warn "如果无法从本机访问，请确认云服务器安全组已放行 ${OPENMAIC_PORT} 端口。"
