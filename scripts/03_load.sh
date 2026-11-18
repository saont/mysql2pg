#!/usr/bin/env bash
# ============================================================
# 03_load.sh —— pgloader 直连加载
#
#   ./03_load.sh --dry-run        只校验连接与转换规则，不写数据
#   ./03_load.sh                  正式加载（目标表已存在则追加，可能主键冲突）
#   ./03_load.sh --fresh          先 DROP 目标表再重建（演练/重跑用，生产慎用）
#
# 日志: work/log/pgloader_<时间戳>.log
# ============================================================
set -euo pipefail
cd "$(dirname "$0")"
if [[ -f ./00_env.local.sh ]]; then source ./00_env.local.sh; else source ./00_env.sh; fi

MODE="load"
case "${1:-}" in
  --dry-run) MODE="dry" ;;
  --fresh)   MODE="fresh" ;;
  "")        MODE="load" ;;
  *) echo "未知参数: $1"; exit 1 ;;
esac

command -v pgloader >/dev/null 2>&1 || {
  cat >&2 <<'EOF'
[!] 未找到 pgloader。安装方式：
    Debian/Ubuntu : apt-get install -y pgloader
    RHEL/CentOS   : yum install -y pgloader   (需 EPEL)
    Docker        : docker run --rm --network host -v $PWD:/src dimitri/pgloader \
                      pgloader /src/pgloader/mysql2pg.load
    macOS         : brew install pgloader
EOF
  exit 1
}

banner "pgloader 版本"
pgloader --version

# ---------- 用环境变量渲染 .load，避免手改密码 ----------
TPL="$(cd .. && pwd)/pgloader/mysql2pg.load"
RUNTIME="$WORKDIR/mysql2pg.runtime.load"

urlenc() { python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$1" 2>/dev/null || printf '%s' "$1"; }

SRC_URL="mysql://$(urlenc "$SRC_USER"):$(urlenc "$SRC_PASS")@${SRC_HOST}:${SRC_PORT}/${SRC_DB}"
DST_URL="postgresql://$(urlenc "$DST_USER"):$(urlenc "$DST_PASS")@${DST_HOST}:${DST_PORT}/${DST_DB}"

sed -e "s#mysql://[^ ]*#${SRC_URL}#" \
    -e "s#postgresql://[^ ]*#${DST_URL}#" \
    -e "s#ALTER SCHEMA '.*' RENAME TO 'public'#ALTER SCHEMA '${SRC_DB}' RENAME TO 'public'#" \
    "$TPL" > "$RUNTIME"
chmod 600 "$RUNTIME"
echo "运行时描述文件: $RUNTIME"

# ---------- 目标库预检 ----------
banner "目标库预检"
"${PSQL[@]}" -c "SELECT version();" -t -A | head -1
existing=$(pc "SELECT count(*) FROM information_schema.tables WHERE table_schema='public' AND table_type='BASE TABLE'")
echo "public schema 现有表数量: ${existing}"
if [[ "$existing" -gt 0 && "$MODE" != "fresh" && "$MODE" != "dry" ]]; then
  echo
  echo "[!] 目标 schema 非空，pgloader 会尝试往已有表追加数据。"
  echo "    如果表结构不一致会大量报错；如果主键已存在会重复键冲突。"
  echo "    确认要全量重灌，请用: ./03_load.sh --fresh"
  read -r -p "    仍要继续？(输入 yes 继续) " ans
  [[ "$ans" == "yes" ]] || { echo "已取消"; exit 1; }
fi

# ---------- 空跑 ----------
banner "空跑校验 (--dry-run)"
pgloader --dry-run --verbose "$RUNTIME" 2>&1 | tail -40

[[ "$MODE" == "dry" ]] && { banner "空跑结束，未写入任何数据"; exit 0; }

# ---------- 正式加载 ----------
TS=$(date +%Y%m%d_%H%M%S)
LOG="$LOGDIR/pgloader_${TS}.log"
banner "开始加载 → 日志 $LOG"

ARGS=(--verbose --root-dir "$WORKDIR")
if [[ "$MODE" == "fresh" ]]; then
  echo "模式: 全量重灌（include drop）"
  ARGS+=(--with "include drop")
else
  echo "模式: 追加加载"
fi

START=$(date +%s)
set +e
pgloader "${ARGS[@]}" "$RUNTIME" 2>&1 | tee "$LOG"
RC=${PIPESTATUS[0]}
set -e
END=$(date +%s)

banner "加载结束"
echo "退出码: $RC    耗时: $(( END - START )) 秒"
echo

# ---------- 结果摘要 ----------
echo "---- 错误行（前 30 条）----"
grep -iE '^\s*(ERROR|FATAL|KABOOM|FATAL error)' "$LOG" | head -30 || echo "  无"
echo
echo "---- 失败对象统计 ----"
grep -ciE 'failed to|ERROR' "$LOG" 2>/dev/null || true
echo
echo "---- 汇总表 ----"
sed -n '/Summary/,$p' "$LOG" | head -40 || tail -25 "$LOG"

if [[ "$RC" -ne 0 ]]; then
  echo
  echo "[X] pgloader 非零退出。常见原因："
  echo "    1) target table already exists —— 加 --fresh"
  echo "    2) duplicate key value violates unique constraint —— 源库有重复数据，或重跑未 drop"
  echo "    3) invalid input syntax for type timestamp: \"0000-00-00\" —— CAST 未生效，检查 load 文件"
  echo "    4) could not connect —— 检查 pg_hba.conf / MySQL 用户 host 权限 / 防火墙"
  echo "    5) MySQL 8.0 caching_sha2_password 认证失败 —— 见 README 的「认证插件」一节"
  exit "$RC"
fi

echo
echo "下一步: psql -f 04_fix.sql   （序列修正、触发器、NOT NULL 还原）"
