#!/usr/bin/env bash
# ============================================================
# 03_load.sh —— pgloader 直连加载
#
#   ./03_load.sh --dry-run        只校验连接与转换规则，不写数据
#   ./03_load.sh                  正式加载（目标表已存在则追加，可能主键冲突）
#   ./03_load.sh --fresh          先 DROP 目标表再重建（演练/重跑用，生产慎用）
#   ./03_load.sh --data-only      只灌数据，不建表（表由应用自己建好时用这条）
#   ./03_load.sh --extra-cast F   把 F 里生效的 column 规则插进 CAST 段
#
# 日志: work/log/pgloader_<时间戳>.log
# ============================================================
set -euo pipefail
cd "$(dirname "$0")"
source ./00_env.sh

# 参数解析放在连通性预检之前 —— -h 不该因为连不上库而失败
MODE="load"
EXTRA_CAST=""
SEEN_FRESH=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)     MODE="dry" ;;
    --fresh)       MODE="fresh"; SEEN_FRESH=1 ;;
    --data-only)   MODE="data" ;;
    --extra-cast)  EXTRA_CAST="${2:-}"; shift ;;
    -h|--help)
      sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    "") ;;
    *) echo "未知参数: $1 （-h 查看帮助）" >&2; exit 1 ;;
  esac
  shift
done

if [[ "$MODE" == "data" && "$SEEN_FRESH" -eq 1 ]]; then
  echo "冲突: --data-only 与 --fresh 不能同时使用" >&2; exit 1
fi
if [[ -n "$EXTRA_CAST" && ! -f "$EXTRA_CAST" ]]; then
  echo "找不到 --extra-cast 指定的文件: $EXTRA_CAST" >&2; exit 1
fi

preflight both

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

# ---------- 注入额外的 CAST 规则 ----------
# 插在 CAST 段的第一条位置，所以每条都要带逗号；注释行一律跳过 ——
# 直接把 out/tinyint1_cast.txt 原样传进来是安全的（全部注释 = 无操作），
# 只有你手工放开的那几行才会生效。
if [[ -n "$EXTRA_CAST" ]]; then
  mint=$(awk -v f="$EXTRA_CAST" -v out="$RUNTIME.new" '
    { print > out }
    /^[[:space:]]*CAST[[:space:]]*$/ && !done {
      while ((getline l < f) > 0) {
        if (l ~ /^[[:space:]]*--/) continue      # 注释行不生效
        sub(/[[:space:]]+--.*$/, "", l)          # 去掉行尾 -- 说明
        sub(/^[[:space:]]+|[[:space:]]+$/, "", l)
        if (l == "") continue
        sub(/,$/, "", l)
        print "     " l "," > out; n++
      }
      close(f); done = 1
    }
    END { close(out); printf "%d", n + 0 }' "$RUNTIME")
  mv "$RUNTIME.new" "$RUNTIME"
  if [[ "${mint:-0}" -eq 0 ]]; then
    echo
    echo "[!] --extra-cast 里没有生效的行（是不是还全部注释着？）"
    echo "    文件: $EXTRA_CAST"
  else
    echo "已注入 $mint 条自定义 CAST 规则"
  fi
fi
chmod 600 "$RUNTIME"
echo "运行时描述文件: $RUNTIME"

# ---------- 目标库预检 ----------
banner "目标库预检"
"${PSQL[@]}" -c "SELECT version();" -t -A | head -1
existing=$(pc "SELECT count(*) FROM information_schema.tables WHERE table_schema='public' AND table_type='BASE TABLE'")
echo "public schema 现有表数量: ${existing}"
if [[ "${existing:-0}" -gt 0 && "$MODE" != "fresh" && "$MODE" != "dry" && "$MODE" != "data" ]]; then
  echo
  echo "[!] 目标 schema 非空，pgloader 会尝试往已有表追加数据。"
  echo "    如果表结构不一致会大量报错；如果主键已存在会重复键冲突。"
  echo "    确认要全量重灌，请用: ./03_load.sh --fresh"
  read -r -p "    仍要继续？(输入 yes 继续) " ans
  [[ "$ans" == "yes" ]] || { echo "已取消"; exit 1; }
fi

# ---------- --data-only：表必须已经存在 ----------
# 表由应用自己的 migration 建出来时，类型是权威的，pgloader 只负责搬数据。
# 这里只做表级存在性核对，列级差异留给 pgloader 的 ERROR 提示。
if [[ "$MODE" == "data" ]]; then
  if [[ "${existing:-0}" -lt 1 ]]; then
    cat >&2 <<EOF
[X] --data-only 要求 public 里已经有表，当前是空的。
    先用应用把 schema 建出来：
      1) 空 PG 库，把 Cloudreve 的 Type 改成 postgres 启动一次，跑完它自带的 migration
      2) pg_dump --schema-only -n public $DST_DB > /tmp/pg_schema.sql   # 留档，作为权威定义
      3) 再执行 ./03_load.sh --data-only
    不用应用建表的话，去掉 --data-only 让 pgloader 自己 create tables。
EOF
    exit 1
  fi
  qc "SELECT table_name FROM information_schema.tables
      WHERE table_schema='$SRC_DB' AND table_type='BASE TABLE' ORDER BY 1" \
    | LC_ALL=C sort -u > "$WORKDIR/.src_tabs.lst"
  pc "SELECT table_name FROM information_schema.tables
      WHERE table_schema='public' AND table_type='BASE TABLE' ORDER BY 1" \
    | LC_ALL=C sort -u > "$WORKDIR/.dst_tabs.lst"
  n_src=$(wc -l < "$WORKDIR/.src_tabs.lst" | tr -d ' ')
  n_dst=$(wc -l < "$WORKDIR/.dst_tabs.lst" | tr -d ' ')
  miss=$(LC_ALL=C comm -23 "$WORKDIR/.src_tabs.lst" "$WORKDIR/.dst_tabs.lst" | tr -d ' ')
  n_miss=$(printf '%s\n' "$miss" | grep -c . || true)
  echo "源库 $n_src 张表 / 目标库 $n_dst 张表"
  if [[ "${n_miss:-0}" -gt 0 ]]; then
    echo "[!] 目标库缺 $n_miss 张表，这些表的数据不会迁移："
    printf '%s\n' $miss | head -10 | sed 's/^/      /'
    echo "    可能是应用 migration 没跑完，或表名大小写不一致。"
    read -r -p "    继续只灌其余表？(输入 yes 继续) " ans
    [[ "$ans" == "yes" ]] || { echo "已取消"; exit 1; }
  else
    echo "[OK] 源库每张表在目标库都有对应"
  fi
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
elif [[ "$MODE" == "data" ]]; then
  echo "模式: 只灌数据（data only，不建表、不建索引、不建外键）"
  ARGS+=(--with "data only")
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
