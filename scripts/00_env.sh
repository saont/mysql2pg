#!/usr/bin/env bash
# ============================================================
# 00_env.sh —— 默认值 + 公共函数（此文件纳入版本管理，不要写真实密码）
# 用法: cp 00_env.sh 00_env.local.sh && vim 00_env.local.sh
#       只需在 00_env.local.sh 里写要覆盖的变量，例如 SRC_HOST/SRC_PASS
#       00_env.local.sh 已在 .gitignore 中，不会被提交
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

# option 文件里 # 会被当注释、空格会截断取值，所以值一律加双引号；
# 引号内的反斜杠和双引号本身要转义，否则密码含这些字符会被悄悄改掉，
# 最终表现就是"密码明明填对了却报 1045"。
_mycnf_val() {
  printf '"%s"' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
}

cat > "$MYCNF" <<EOF
[client]
host=$(_mycnf_val "$SRC_HOST")
port=$(_mycnf_val "$SRC_PORT")
user=$(_mycnf_val "$SRC_USER")
password=$(_mycnf_val "$SRC_PASS")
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

# ---------- 连通性预检 ----------
# 必须在任何步骤之前跑：否则 mysql 报 1045 时，qc 的返回值被管道吃掉，
# 脚本会继续往下"成功"执行，产出一份全是空值的报告，比直接报错更误导人。
preflight_mysql() {
  local err code seen_host
  if err=$( "${MYSQL[@]}" -N -B -e 'SELECT 1' "$SRC_DB" 2>&1 ); then
    return 0
  fi
  code=$(printf '%s\n' "$err" | sed -n 's/^ERROR \([0-9]\{4\}\).*/\1/p' | head -1)
  seen_host=$(printf '%s\n' "$err" | sed -n "s/.*for user '[^']*'@'\([^']*\)'.*/\1/p" | head -1)

  printf '\n\033[1;31m[源库连接失败]\033[0m\n' >&2
  printf '  %s\n' "$err" >&2
  printf '  连接参数: %s@%s:%s/%s\n' "$SRC_USER" "$SRC_HOST" "$SRC_PORT" "$SRC_DB" >&2

  case "${code:-}" in
    1045)
      printf '\n  账号或授权不匹配。服务端看到的来源主机是: %s\n' "${seen_host:-未知}" >&2
      printf '  即：MySQL 按 "用户@来源主机" 匹配授权，%s 这组授权不存在或密码不对。\n\n' \
        "'${SRC_USER}'@'${seen_host:-?}'" >&2
      printf '  1) 用管理员账号查这个用户有哪些 host：\n' >&2
      printf "       SELECT user, host, plugin FROM mysql.user WHERE user='%s';\n" "$SRC_USER" >&2
      printf '     若只有 localhost/127.0.0.1，而实际来源是 %s，那就永远匹配不上。\n\n' \
        "${seen_host:-远端地址}" >&2
      printf '  2) 补授权（host 用 %% 表示任意来源，适合迁移只读账号）：\n' >&2
      printf "       CREATE USER '%s'@'%%' IDENTIFIED WITH mysql_native_password BY '<密码>';\n" "$SRC_USER" >&2
      printf "       GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, LOCK TABLES, PROCESS, RELOAD,\n" >&2
      printf "             REPLICATION CLIENT ON \`%s\`.* TO '%s'@'%%';\n" "$SRC_DB" "$SRC_USER" >&2
      printf "       FLUSH PRIVILEGES;\n\n" >&2
      printf '  3) 若密码含 # 空格 引号 反斜杠，检查 %s 里 password= 那行是否被截断：\n' "$MYCNF" >&2
      printf '       sed -n "/^password=/p" %s\n' "$MYCNF" >&2
      ;;
    1044)
      printf '\n  账号存在，但没有 %s 库的权限。\n' "$SRC_DB" >&2
      printf "       SHOW GRANTS FOR '%s'@'%s';\n" "$SRC_USER" "${seen_host:-%}" >&2
      ;;
    1049)
      printf '\n  库 %s 不存在，或账号无权看到它。核对 SRC_DB。\n' "$SRC_DB" >&2
      ;;
    2002|2003)
      printf '\n  连不上 %s:%s。依次查：容器端口是否映射、bind-address 是否为 0.0.0.0、\n' \
        "$SRC_HOST" "$SRC_PORT" >&2
      printf '  防火墙、以及 127.0.0.1 是否被 skip-networking 之外的原因挡掉。\n' >&2
      ;;
    2059|1524)
      printf "\n  认证插件不兼容：客户端加载不了 caching_sha2_password。\n" >&2
      printf "  该账号需改为 mysql_native_password（MySQL 8.4+ 需先启用该插件）：\n" >&2
      printf "       ALTER USER '%s'@'%%' IDENTIFIED WITH mysql_native_password BY '<密码>';\n" \
        "$SRC_USER" >&2
      ;;
  esac
  printf '\n  详细排查见 README「账号与授权」一节。\n' >&2
  exit 1
}

preflight_pg() {
  local err
  if err=$( "${PSQL[@]}" -t -A -c 'SELECT 1' 2>&1 ); then
    return 0
  fi
  printf '\n\033[1;31m[目标库连接失败]\033[0m\n' >&2
  printf '  %s\n' "$err" >&2
  printf '  连接参数: %s@%s:%s/%s\n' "$DST_USER" "$DST_HOST" "$DST_PORT" "$DST_DB" >&2
  printf '\n  常见原因：库未创建、pg_hba.conf 未放行该来源、密码错、服务未监听外部地址。\n' >&2
  printf '  手工验证： PGPASSWORD=xxx psql -h %s -p %s -U %s -d postgres -c "\\l"\n' \
    "$DST_HOST" "$DST_PORT" "$DST_USER" >&2
  exit 1
}

# 用法: preflight mysql | preflight pg | preflight both
preflight() {
  case "${1:-both}" in
    mysql) preflight_mysql ;;
    pg)    preflight_pg ;;
    both)  preflight_mysql; preflight_pg ;;
    *)     echo "preflight: 未知参数 $1" >&2; exit 2 ;;
  esac
}

# ---------- 加载本地覆盖 ----------
# 哨兵变量不能省：
# 00_env.local.sh 通常由本文件 cp 而来，它末尾也会执行到这一段。
# 若不加哨兵，就会 source 自己 → 无限递归 → 栈溢出 → bash 段错误(error 6)。
if [[ -z "${_M2P_ENV_LOADED:-}" ]]; then
  _M2P_ENV_LOADED=1
  if [[ -f "${_ENV_DIR}/00_env.local.sh" ]]; then
    # shellcheck disable=SC1091
    source "${_ENV_DIR}/00_env.local.sh"
  fi
fi
