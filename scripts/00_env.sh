#!/usr/bin/env bash
# ============================================================
# 00_env.sh —— 唯一需要你修改的文件
# 用法: cp 00_env.sh 00_env.local.sh && vim 00_env.local.sh
#       然后其余脚本会自动 source 00_env.local.sh（若存在）
# ============================================================
set -euo pipefail

# ---------- 源: MySQL ----------
export SRC_HOST="${SRC_HOST:-127.0.0.1}"
export SRC_PORT="${SRC_PORT:-3306}"
export SRC_USER="${SRC_USER:-migrator}"
export SRC_PASS="${SRC_PASS:-}"
export SRC_DB="${SRC_DB:-appdb}"

# ---------- 目标: PostgreSQL ----------
export DST_HOST="${DST_HOST:-127.0.0.1}"
export DST_PORT="${DST_PORT:-5432}"
export DST_USER="${DST_USER:-postgres}"
export DST_PASS="${DST_PASS:-}"
export DST_DB="${DST_DB:-appdb}"

# ---------- 工作目录 ----------
# 所有导出文件、报告、日志都落在这里，建议放到数据盘。
# 默认放在 mysql2pg/work（项目根目录下），可用 WORKDIR=... 覆盖。
_ENV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export WORKDIR="${WORKDIR:-${_ENV_DIR}/../work}"
mkdir -p "$WORKDIR"
WORKDIR="$(cd "$WORKDIR" && pwd)"
export WORKDIR
export OUTDIR="${WORKDIR}/out"
export LOGDIR="${WORKDIR}/log"
mkdir -p "$OUTDIR" "$LOGDIR"

# ---------- MySQL 客户端封装 ----------
# 用 defaults-extra-file 而不是 -p，避免密码出现在 ps 和 shell history 里
MYCNF="${WORKDIR}/.my.cnf"
cat > "$MYCNF" <<EOF
[client]
host=${SRC_HOST}
port=${SRC_PORT}
user=${SRC_USER}
password=${SRC_PASS}
default-character-set=utf8mb4
connect-timeout=30
EOF
chmod 600 "$MYCNF"

export MYCNF
export MYSQL=(mysql "--defaults-extra-file=${MYCNF}" --default-character-set=utf8mb4)
export MYSQLDUMP=(mysqldump "--defaults-extra-file=${MYCNF}")

# ---------- PostgreSQL 客户端封装 ----------
export PGHOST="$DST_HOST"
export PGPORT="$DST_PORT"
export PGUSER="$DST_USER"
export PGPASSWORD="$DST_PASS"
export PGDATABASE="$DST_DB"
# 统一时区与编码，避免两端时钟/字符集解释不一致
export PGTZ="${PGTZ:-UTC}"
export PGCLIENTENCODING="${PGCLIENTENCODING:-UTF8}"
export PSQL=(psql -X -q -v ON_ERROR_STOP=1)

# ---------- 便捷函数 ----------
# 在源库上执行 SQL，制表符分隔、无表头，便于 awk/cut 处理
# 显式 </dev/null：避免在 while read 循环里吃掉循环的输入流
qc() { "${MYSQL[@]}" -N -B -e "$1" "$SRC_DB" </dev/null; }

# 在目标库上执行 SQL，仅返回值
pc() { "${PSQL[@]}" -t -A -c "$1" </dev/null; }

# 打印横幅
banner() { printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }

# 检查依赖
require_bin() {
  for b in "$@"; do
    command -v "$b" >/dev/null 2>&1 || { echo "缺少依赖: $b" >&2; exit 1; }
  done
}

# 加载本地覆盖
if [[ -f "$(dirname "${BASH_SOURCE[0]}")/00_env.local.sh" ]]; then
  # shellcheck disable=SC1091
  source "$(dirname "${BASH_SOURCE[0]}")/00_env.local.sh"
fi
